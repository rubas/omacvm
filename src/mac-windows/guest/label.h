// Text for the window, as a texture.
#pragma once
#include <GLES2/gl2.h>

// Draws the lines of `text` centred and at most `room` pixels wide, the last one
// paler when `hint` is set. Writes the size of the texture it made.
void label_draw(GLuint texture, const char *text, const char *hint, int room, double scale, int size[2]);
