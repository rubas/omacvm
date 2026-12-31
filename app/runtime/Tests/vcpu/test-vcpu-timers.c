/*
 * The guest's timers on time (qemu-hvf-vcpu-timers.patch, ADR 0083): the
 * patch's own omacvm_vcpu_timers() on threads like QEMU's vCPU threads. It
 * gives a thread macOS's latency tier 0 and leaves its priority; the clock
 * saver's group (ADR 0073) keeps the tier when a thread joins and leaves;
 * OMACVM_VCPU_TIMERS=default leaves the thread alone.
 */
#include "qemu/omacvm-vcpu-clock-saver.h"
#include <mach/mach.h>
#include <mach/thread_policy.h>
#include <pthread/qos.h>
#include "timers.inc"

static int failed;
#define CHECK(c, msg) do { if (!(c)) { fprintf(stderr, "FAIL: %s\n", msg); failed = 1; } } while (0)

typedef struct {
    int prio;
    integer_t tier;
    qos_class_t qos;
} Sched;

typedef struct {
    const char *said;
    Sched before, after, joined, left;
    bool in;
} Result;

static Sched sched_now(void)
{
    thread_latency_qos_policy_data_t lat = { 0 };
    thread_extended_info_data_t info = { 0 };
    mach_msg_type_number_t n = THREAD_LATENCY_QOS_POLICY_COUNT;
    boolean_t def = false;
    Sched s = { 0 };

    thread_policy_get(pthread_mach_thread_np(pthread_self()), THREAD_LATENCY_QOS_POLICY,
                      (thread_policy_t)&lat, &n, &def);
    s.tier = lat.thread_latency_qos_tier;
    n = THREAD_EXTENDED_INFO_COUNT;
    thread_info(pthread_mach_thread_np(pthread_self()), THREAD_EXTENDED_INFO, (thread_info_t)&info, &n);
    s.prio = info.pth_priority;
    pthread_get_qos_class_np(pthread_self(), &s.qos, NULL);
    return s;
}

static void *vcpu(void *arg)
{
    Result *r = arg;
    OmacvmVcs s = { .joined = false };

    r->before = sched_now();
    r->said = omacvm_vcpu_timers();
    r->after = sched_now();
    r->in = omacvm_vcs_follow(&s, true);
    r->joined = sched_now();
    omacvm_vcs_follow(&s, false);
    r->left = sched_now();
    return NULL;
}

static Result run(void)
{
    Result r = { 0 };
    pthread_t t;

    pthread_create(&t, NULL, vcpu, &r);
    pthread_join(t, NULL);
    return r;
}

int main(void)
{
    Result r;

    unsetenv("OMACVM_VCPU_TIMERS");
    r = run();
    CHECK(strcmp(r.said, "on time (latency tier 0)") == 0, "the line for tier 0");
    CHECK(r.before.tier != LATENCY_QOS_TIER_0, "a new thread is in latency tier 0 already: the test shows nothing");
    CHECK(r.after.tier == LATENCY_QOS_TIER_0, "the thread is not in latency tier 0");
    CHECK(r.after.prio == r.before.prio, "latency tier 0 changed the thread's priority");
    CHECK(r.in, "the thread did not join the clock saver's group");
    CHECK(r.joined.tier == LATENCY_QOS_TIER_0 && r.left.tier == LATENCY_QOS_TIER_0,
          "the clock saver's group changed the timer tier");
    CHECK(r.joined.prio == r.before.prio && r.left.prio == r.before.prio,
          "the clock saver's group changed the priority");

    setenv("OMACVM_VCPU_TIMERS", "default", 1);
    r = run();
    CHECK(strcmp(r.said, "default (OMACVM_VCPU_TIMERS)") == 0, "the line for the default");
    CHECK(r.after.tier == r.before.tier && r.after.prio == r.before.prio && r.after.qos == r.before.qos,
          "OMACVM_VCPU_TIMERS=default changed the thread");

    setenv("OMACVM_VCPU_TIMERS", "", 1);
    CHECK(strcmp(run().said, "on time (latency tier 0)") == 0, "an empty value is not the default way");

    if (failed) {
        return 1;
    }
    printf("vcpu-timers: ok\n");
    return 0;
}
