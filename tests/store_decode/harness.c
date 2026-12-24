#include <stdio.h>
#include "../../build/ntdll-unix/ios_store_decode.h"
int main(void){ unsigned insn; uint64_t x[32]; unsigned char v[32][16]; struct ios_gen_store o;
 for(int i=0;i<31;i++) x[i]=0x10000+i*0x100; x[31]=0x70000;
 for(int i=0;i<32;i++) for(int b=0;b<16;b++) v[i][b]=(unsigned char)(i*16+b+1);
 while(scanf("%x",&insn)==1){ if(!ios_gen_store_decode(insn,x,(const unsigned char(*)[16])v,&o)){puts("NO");continue;}
  printf("%llx %u ",(unsigned long long)o.ea,o.size); for(unsigned i=0;i<o.size;i++) printf("%02x",o.data[i]);
  printf(" %d %llx\n",o.wb,(unsigned long long)o.base_new);} return 0; }
