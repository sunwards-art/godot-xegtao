// Ray-traced G-buffer and ambient-occlusion ground truth for the analytic scenes.
window.LAB_TRACER = {
COMMON: `
uniform sampler2D uPrims; uniform int uPrimCount;
uniform mat3 uCamRot; uniform vec3 uCamPos; uniform vec4 uUnproj; uniform vec2 uRes;
struct Prim { int t; vec3 c; vec3 h; mat3 r; };
Prim getPrim(int i){ Prim p; vec4 a=texelFetch(uPrims,ivec2(0,i),0),b=texelFetch(uPrims,ivec2(1,i),0);
  p.t=int(a.x); p.c=a.yzw; p.h=b.xyz; p.r=mat3(texelFetch(uPrims,ivec2(2,i),0).xyz,texelFetch(uPrims,ivec2(3,i),0).xyz,texelFetch(uPrims,ivec2(4,i),0).xyz); return p; }
// nearest hit t in (tmin,tmax) or -1; n = world normal. Solid primitives: hits from inside count.
float hitPrim(Prim p, vec3 ro, vec3 rd, float tmin, float tmax, out vec3 n){
  vec3 o=(ro-p.c)*p.r, d=rd*p.r; n=vec3(0);
  if(p.t==1){ float b=dot(o,d),c=dot(o,o)-p.h.x*p.h.x,q=b*b-c; if(q<0.)return -1.; q=sqrt(q); float t=-b-q; if(t<tmin)t=-b+q; if(t<tmin||t>tmax)return -1.; n=(ro+rd*t-p.c)/p.h.x; return t; }
  if(p.t==0){ vec3 m=1./(d+vec3(equal(d,vec3(0)))*1e-9), k=abs(m)*p.h, a=-m*o-k, b=-m*o+k; float tn=max(max(a.x,a.y),a.z), tf=min(min(b.x,b.y),b.z);
    if(tn>tf||tf<tmin)return -1.; float t=tn<tmin?tf:tn; if(t<tmin||t>tmax)return -1.;
    vec3 l=(o+d*t)/p.h, e=abs(l); vec3 ln=e.x>e.y&&e.x>e.z?vec3(sign(l.x),0,0):(e.y>e.z?vec3(0,sign(l.y),0):vec3(0,0,sign(l.z))); n=p.r*ln; return t; }
  float A=dot(d.xz,d.xz),B=dot(o.xz,d.xz),C=dot(o.xz,o.xz)-p.h.x*p.h.x; float t0=-1e9,t1=1e9;
  if(A>1e-12){ float q=B*B-A*C; if(q<0.)return -1.; q=sqrt(q); t0=(-B-q)/A; t1=(-B+q)/A; } else if(C>0.)return -1.;
  float my=1./(abs(d.y)<1e-9?1e-9:d.y), a=(-p.h.y-o.y)*my,b=(p.h.y-o.y)*my; float c0=min(a,b),c1=max(a,b);
  float tn=max(t0,c0),tf=min(t1,c1); if(tn>tf||tf<tmin)return -1.; float t=tn<tmin?tf:tn; if(t<tmin||t>tmax)return -1.;
  vec3 l=o+d*t; bool side=(tn<tmin)?(t1<c1):(t0>c0); n=p.r*(side?vec3(l.x,0,l.z)/p.h.x:vec3(0,sign(l.y),0)); return t; }
`,
GBUFFER: `
layout(location=0) out vec4 oG; // view normal xyz (+Z to camera), linear depth (0 = sky)
void main(){ vec2 uv=gl_FragCoord.xy/uRes; vec3 dv=vec3(uv*uUnproj.xy+uUnproj.zw,-1.); vec3 rd=uCamRot*dv; float L=length(rd); rd/=L;
  float best=1e9; vec3 bn=vec3(0);
  for(int i=0;i<uPrimCount;i++){ vec3 n; float t=hitPrim(getPrim(i),uCamPos,rd,1e-3,best,n); if(t>0.){best=t;bn=n;} }
  if(best>1e8){oG=vec4(0);return;} vec3 vn=normalize(bn*uCamRot); oG=vec4(vn,best/L); }`,
TRUTH: `
uniform sampler2D uG; uniform float uRadius; uniform float uSoft; uniform int uRays; uniform int uSeed;
layout(location=0) out vec4 oA;
uint pcg(inout uint s){ s=s*747796405u+2891336453u; uint w=((s>>((s>>28u)+4u))^s)*277803737u; return (w>>22u)^w; }
void main(){ ivec2 px=ivec2(gl_FragCoord.xy); vec4 g=texelFetch(uG,px,0); if(g.w<=0.){oA=vec4(1);return;}
  vec2 uv=gl_FragCoord.xy/uRes; vec3 vp=vec3(uv*uUnproj.xy+uUnproj.zw,-1.)*g.w; vec3 N=normalize(uCamRot*g.xyz); vec3 P=uCamPos+uCamRot*vp+N*(1e-4*g.w+5e-5);
  int idx[64]; int cnt=0;
  for(int i=0;i<uPrimCount&&cnt<64;i++){ Prim p=getPrim(i); vec3 o=(P-p.c)*p.r; vec3 q=max(abs(o)-p.h,0.); if(dot(q,q)>uRadius*uRadius)continue; vec3 ln=N*p.r; if(dot(p.c-P,N)+dot(abs(ln),p.h)<=0.)continue; idx[cnt++]=i; }
  vec3 T=normalize(abs(N.y)<.9?cross(N,vec3(0,1,0)):cross(N,vec3(1,0,0))),B=cross(N,T); uint s=uint(px.x)*1973u+uint(px.y)*9277u*65u+uint(uSeed)*26699u; pcg(s);
  float r0=float(pcg(s)&0xffffffu)/16777216., r1=float(pcg(s)&0xffffffu)/16777216.; float vis=0.;
  for(int k=0;k<uRays;k++){ float u=fract((float(k)+.5)/float(uRays)+r0), v=fract(float(k)*.6180339887+r1); float r=sqrt(u),a=6.2831853*v; vec3 d=T*(r*cos(a))+B*(r*sin(a))+N*sqrt(max(0.,1.-u));
    float best=uRadius; bool h=false; for(int j=0;j<cnt;j++){ vec3 n; float t=hitPrim(getPrim(idx[j]),P,d,0.,best,n); if(t>=0.){best=t;h=true;} }
    vis+=h?smoothstep(uSoft,1.,best/uRadius)*step(uSoft,.999):1.; }
  oA=vec4(vis/float(uRays)); }`
};
