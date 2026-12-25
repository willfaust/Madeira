/* OpenGL under Wine: a window, a context, a picture read back pixel by pixel.
 *   glcheck.exe [frames to show] */
#include <windows.h>
#include <GL/gl.h>
#include <stdio.h>
#include <stdlib.h>

static int failed, checks;
static void check(int ok, const char *what, unsigned got) {
    checks++;
    failed += !ok;
    printf("%s %s (%06x)\n", ok ? "ok  " : "FAIL", what, got);
}
static unsigned pixel(int x, int y) {
    unsigned char p[4] = { 0 };
    glReadPixels(x, y, 1, 1, GL_RGBA, GL_UNSIGNED_BYTE, p);
    return p[0] << 16 | p[1] << 8 | p[2];
}
static int near_(unsigned a, unsigned b) {
    for (int s = 0; s < 24; s += 8) if (abs((int)(a >> s & 255) - (int)(b >> s & 255)) > 3) return 0;
    return 1;
}
typedef GLuint (APIENTRY *CreateShader)(GLenum);
typedef void (APIENTRY *ShaderSource)(GLuint, GLsizei, const char *const *, const GLint *);
typedef void (APIENTRY *Obj)(GLuint);
typedef GLuint (APIENTRY *CreateProgram)(void);
typedef void (APIENTRY *Attach)(GLuint, GLuint);
typedef void (APIENTRY *GetIv)(GLuint, GLenum, GLint *);

int main(int argc, char **argv) {
    int frames = argc > 1 ? atoi(argv[1]) : 60;
    HWND w = CreateWindowA("static", "OpenGL", WS_POPUP | WS_VISIBLE, 0, 0, 640, 480, NULL, NULL, NULL, NULL);
    HDC dc = GetDC(w);
    PIXELFORMATDESCRIPTOR f = { sizeof f, 1, PFD_DRAW_TO_WINDOW | PFD_SUPPORT_OPENGL | PFD_DOUBLEBUFFER, PFD_TYPE_RGBA, 32 };
    f.cDepthBits = 24;
    int n = ChoosePixelFormat(dc, &f);
    check(n && SetPixelFormat(dc, n, &f), "pixel format", n);
    HGLRC gl = wglCreateContext(dc);
    check(gl && wglMakeCurrent(dc, gl), "context", GetLastError());
    if (failed) return 1;
    printf("%s | %s | %s\n", glGetString(GL_VENDOR), glGetString(GL_RENDERER), glGetString(GL_VERSION));
    glViewport(0, 0, 640, 480);
    glClearColor(0.2f, 0.4f, 0.6f, 1);
    glClear(GL_COLOR_BUFFER_BIT | GL_DEPTH_BUFFER_BIT);
    check(near_(pixel(10, 10), 0x336699), "clear", pixel(10, 10));
    glBegin(GL_TRIANGLES);
    glColor3f(1, 0.5f, 0);
    glVertex2f(-0.5f, -0.5f); glVertex2f(0.5f, -0.5f); glVertex2f(0, 0.5f);
    glEnd();
    check(near_(pixel(320, 200), 0xff8000), "a triangle", pixel(320, 200));
    check(near_(pixel(10, 470), 0x336699), "and nothing outside it", pixel(10, 470));
    CreateShader cs = (CreateShader)wglGetProcAddress("glCreateShader");
    if (cs) {
        ShaderSource ss = (ShaderSource)wglGetProcAddress("glShaderSource");
        Obj compile = (Obj)wglGetProcAddress("glCompileShader"), link = (Obj)wglGetProcAddress("glLinkProgram"), use = (Obj)wglGetProcAddress("glUseProgram");
        CreateProgram cp = (CreateProgram)wglGetProcAddress("glCreateProgram");
        Attach at = (Attach)wglGetProcAddress("glAttachShader");
        GetIv iv = (GetIv)wglGetProcAddress("glGetProgramiv");
        const char *v = "#version 120\nvoid main() { gl_Position = gl_Vertex; }", *p = "#version 120\nvoid main() { gl_FragColor = vec4(gl_FragCoord.x / 640.0, 0.25, 0.75, 1.0); }";
        GLuint a = cs(0x8B31), b = cs(0x8B30), prog = cp();
        GLint ok = 0;
        ss(a, 1, &v, NULL); compile(a); ss(b, 1, &p, NULL); compile(b);
        at(prog, a); at(prog, b); link(prog); iv(prog, 0x8B82, &ok);
        check(ok, "a shader program", ok);
        use(prog);
        glRectf(-1, -1, 1, 1);
        check(near_(pixel(320, 240), 0x8040bf), "drawn with it", pixel(320, 240));
        use(0);
    } else check(0, "glCreateShader", 0);
    DWORD t0 = GetTickCount();
    for (int i = 0; i < frames; i++) {
        glClear(GL_COLOR_BUFFER_BIT | GL_DEPTH_BUFFER_BIT);
        glLoadIdentity();
        glRotatef(i * 3.0f, 0, 0, 1);
        glBegin(GL_TRIANGLES);
        glColor3f(1, 0, 0); glVertex2f(-0.6f, -0.5f);
        glColor3f(0, 1, 0); glVertex2f(0.6f, -0.5f);
        glColor3f(0, 0, 1); glVertex2f(0, 0.7f);
        glEnd();
        SwapBuffers(dc);
        MSG m;
        while (PeekMessageA(&m, NULL, 0, 0, PM_REMOVE)) DispatchMessageA(&m);
    }
    printf("%d frames in %lu ms\n", frames, GetTickCount() - t0);
    check(glGetError() == 0, "no error", glGetError());
    printf("%d checks, %d failed\n", checks, failed);
    return failed;
}
