/* reads "hexinsn" per line, prints 1/0 whether ios_gen_store_decode accepts it */
#include <stdio.h>
#include "../../build/ntdll-unix/ios_store_decode.h"
int main(void){ unsigned insn; uint64_t x[32]; unsigned char v[32][16]; struct ios_gen_store o;
 memset(x,0,sizeof x); memset(v,0,sizeof v);
 while(scanf("%x",&insn)==1) printf("%d\n", ios_gen_store_decode(insn,x,(const unsigned char(*)[16])v,&o)); return 0; }
