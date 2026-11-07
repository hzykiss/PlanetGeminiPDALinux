/* 往抽象 unix socket 发 {u32 1, u32 cmd}（地址长度 110）：
 * socket(AF_UNIX, SOCK_DGRAM) → connect(name,110) → write(msg8) ×N
 * 用法（硬编码）: hal110 依次发 0x65、0x66 到 mtk_hal2mnl */
typedef long i32; typedef unsigned long u32;
struct sa { unsigned short f; char p[108]; };
static inline i32 sc3(i32 n,i32 a,i32 b,i32 c){
	register i32 r7 __asm__("r7")=n; register i32 r0 __asm__("r0")=a;
	register i32 r1 __asm__("r1")=b; register i32 r2 __asm__("r2")=c;
	__asm__ volatile("svc 0":"+r"(r0):"r"(r7),"r"(r1),"r"(r2):"memory"); return r0; }
static inline i32 sc2(i32 n,i32 a,i32 b){
	register i32 r7 __asm__("r7")=n; register i32 r0 __asm__("r0")=a; register i32 r1 __asm__("r1")=b;
	__asm__ volatile("svc 0":"+r"(r0):"r"(r7),"r"(r1):"memory"); return r0; }
static void ps(const char*s){ i32 n=0; while(s[n]) n++; sc3(4,1,(i32)s,n); }
static void ph(u32 v){ char t[12]; int i=0; if(!v){ps("0");return;} while(v){int d=v&0xf;t[i++]="0123456789abcdef"[d];v>>=4;} while(i){char c[3];c[0]=t[--i];c[1]=0;ps(c);} }
static void pd(i32 v){ char t[12]; int i=0; if(v<0){ps("-");v=-v;} do{t[i++]='0'+v%10;v/=10;}while(v); while(i){char c[3];c[0]=t[--i];c[1]=0;ps(c);} }
void _start(void){
	struct sa a; int i; const char *name="mtk_hal2mnl";
	a.f=1; for(i=0;i<108;i++) a.p[i]=0;
	for(i=0;name[i];i++) a.p[i+1]=name[i];     /* p[0]=0 → 抽象地址 */
	i32 fd=sc3(281,1,2,0);                      /* socket(AF_UNIX, SOCK_DGRAM) */
	if(fd<0){ ps("socket 失败\n"); sc2(93,1,0); }
	i32 r=sc3(283,fd,(i32)&a,110);              /* connect(…, 110) */
	ps("connect -> "); pd(r); ps("\n");
	i32 cmds[2]; cmds[0]=0x65; cmds[1]=0x66;
	for(i=0;i<2;i++){
		u32 msg[2]; msg[0]=1; msg[1]=(u32)cmds[i];
		i32 n=sc3(4,fd,(i32)msg,8);             /* write(fd, msg, 8) */
		ps("write "); ph((u32)cmds[i]); ps(" -> "); pd(n); ps("\n");
	}
	sc2(6,fd,0);
	sc2(93,0,0);
}
