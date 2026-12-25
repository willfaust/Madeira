// Where CreateDIBSection's bits land (paged memory: above 4 GB when allowed).
#include <windows.h>
#include <stdio.h>
int main(void) {
  BITMAPINFO bi = {0};
  bi.bmiHeader.biSize = sizeof(bi.bmiHeader);
  bi.bmiHeader.biWidth = 2556; bi.bmiHeader.biHeight = -1179; bi.bmiHeader.biPlanes = 1; bi.bmiHeader.biBitCount = 32;
  void *bits = NULL;
  HBITMAP b = CreateDIBSection(NULL, &bi, DIB_RGB_COLORS, &bits, NULL, 0);
  printf("DIB %p bits %p (%s 4 GB)\n", (void *)b, bits, (UINT_PTR)bits >> 32 ? "above" : "below");
  if (bits) { ((unsigned *)bits)[0] = 0x12345678; ((unsigned *)bits)[2556 * 1179 - 1] = 0x9abcdef0; printf("wrote ok\n"); }
  return 0;
}
