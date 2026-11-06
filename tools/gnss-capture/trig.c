/* Minimal armv7 trigger: connect to a unix socket path and send 8-byte HAL messages.
   usage: trig <path> <hexcmd> [hexcmd...]   (raw syscalls only) */
typedef unsigned int u32; typedef unsigned long u32l;
static long sc3(long n,long a,long b,long c){long r;__asm__ volatile("mov r7,%1;mov r0,%2;mov r1,%3;mov r2,%4;svc 0;mov %0,r0":"=r"(r):"r"(n),"r"(a),"r"(b),"r"(c):"r7","memory");return r;}
static long sc1(long n,long a){long r;__asm__ volatile("mov r7,%1;mov r0,%2;svc 0;mov %0,r0":"=r"(r):"r"(n),"r"(a):"r7","memory");return r;}
static long sc0(long n){long r;__asm__ volatile("mov r7,%1;svc 0;mov %0,r0":"=r"(r):"r"(n):"r7","memory");return r;}
static int slen(const char*s){int n=0;while(s[n])n++;return n;}
static unsigned hv(char c){return c<='9'?(unsigned)(c-'0'):(unsigned)((c|32)-'a'+10);}
int _start(void){
  char**ap=(char**)0x7ffffff0; /* unused placeholder */
  (void)ap;
  /* argv via stack: use inline asm to read from initial sp */
  unsigned long *sp; __asm__ volatile("mov %0,sp":"=r"(sp));
  int argc=(int)sp[0]; char**argv=(char**)(sp+1);
  if(argc<3){ sc3(4,1,(long)"usage: trig <path> <hexcmd>...\n",35); sc1(1,1); }
  const char*path=argv[1];
  struct { unsigned short f; char p[110]; } sa; /* sockaddr_un */
  int i; for(i=0;i<110;i++) sa.p[i]=0; sa.f=1; /* AF_UNIX */
  for(i=0;path[i]&&i<108;i++) sa.p[i]=path[i];
  int fd=(int)sc3(281,1,1,0); /* socket(AF_UNIX, SOCK_STREAM, 0) */
  if(fd<0){ sc3(4,2,(long)"socket failed\n",14); sc1(1,2); }
  long r=sc3(283,fd,(long)&sa,sizeof(sa)); /* connect */
  if(r<0){ sc3(4,2,(long)"connect failed\n",15); sc1(1,3); }
  char msg[8];
  for(i=2;i<argc;i++){
    const char*h=argv[i]; unsigned v=0; while(*h) v=(v<<4)|hv(*h++);
    msg[0]=1;msg[1]=0;msg[2]=0;msg[3]=0;msg[4]=(char)v;msg[5]=0;msg[6]=0;msg[7]=0;
    sc3(4,fd,(long)msg,8);
  }
  sc1(57,fd); /* close */
  sc1(1,0);
  return 0;
}
