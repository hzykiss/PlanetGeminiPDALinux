/* liblogw.c — 只拦 write()：不碰 open/read，所以 mnld 照常打开真 /dev/stpgps 并把
 * 数据发给真 DSP，我们只是把发出去的内容抄一份到日志里。
 * 这是唯一"不改变 mnld 行为"的抓包方式：拦 open 会把它弄坏（实测）。
 * 构建（armv7 自由式，无 libc）：
 *   clang --target=armv7-linux-gnueabi -shared -fPIC -nostdlib -O2 -ffreestanding \
 *         -fno-builtin -fno-stack-protector -fuse-ld=lld -o liblogw.so liblogw.c
 * 日志：/data/misc/gps/wr.log，每行 "W fd len hex"（len>=8 才记录）。 */
typedef long i32; typedef unsigned long u32; typedef unsigned char u8;
#define SYS_WRITE 4
#define SYS_OPEN 5
#define O_WRONLY 1
#define O_CREAT 64
#define O_APPEND 1024
#define MAXPAY 4096
static inline i32 sc(i32 n,i32 a,i32 b,i32 c,i32 d){
	register i32 r7 __asm__("r7")=n; register i32 r0 __asm__("r0")=a;
	register i32 r1 __asm__("r1")=b; register i32 r2 __asm__("r2")=c;
	register i32 r3 __asm__("r3")=d;
	__asm__ volatile("svc 0":"+r"(r0):"r"(r7),"r"(r1),"r"(r2),"r"(r3):"memory");
	return r0;
}
extern int *__errno(void);
static i32 sx(i32 n,i32 a,i32 b,i32 c,i32 d){
	i32 r=sc(n,a,b,c,d);
	if(r<0 && r>-4096) *__errno()=(int)-r;
	return r;
}
static char line[8400]; static int outn; static int logfd=-1;
static void pch(char c){ if(outn<(int)sizeof(line)) line[outn++]=c; }
static void ps(const char*s){ while(*s) pch(*s++); }
static void phex(u8 v){ pch("0123456789abcdef"[v>>4]); pch("0123456789abcdef"[v&0xf]); }
static void pdec(i32 v){ char t[12]; int i=0; if(v<0){pch('-');v=-v;} do{t[i++]='0'+v%10;v/=10;}while(v); while(i) pch(t[--i]); }
static void flush(void){
	if(logfd<0) logfd=(int)sx(SYS_OPEN,(i32)"/data/misc/gps/wr.log",O_WRONLY|O_CREAT|O_APPEND,0644,0);
	if(logfd>=0) sx(SYS_WRITE,logfd,(i32)line,outn,0);
	outn=0;
}
i32 write(int fd, const void *buf, unsigned long n)
{
	i32 r=sx(SYS_WRITE,fd,(i32)buf,n,0);
	if(r>0 && n>=8){
		unsigned long k, lim = n>(MAXPAY/2)?(MAXPAY/2):n;
		ps("W "); pdec(fd); pch(' '); pdec((i32)n); pch(' ');
		for(k=0;k<lim;k++) phex(((const u8*)buf)[k]);
		pch('\n'); flush();
	}
	return r;
}
