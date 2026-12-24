// GT-VBAO for comparison: visibility bitmask (Therrien et al. 2023) with sectors of equal GTAO cosine measure
// (Jimenez et al. 2016). Shares DiscAO's inputs, 4x4 pattern tile and filter, so only the occlusion model differs.
window.LAB_VBAO = `
uniform float u_thick;
float vb_cdf(float h,float n){ return (cos(n)+2.*h*sin(n)-cos(2.*h-n))*.25; } // GTAO inner integral from 0 to h, h>=0
float vb_measure(float t,float n){ return t>=0.?vb_cdf(t,n):-vb_cdf(-t,-n); }
vec2 dao_trace(ivec2 px,float z,vec3 n,vec3 g){
  vec2 uv=(vec2(px)+.5)*dao.ao_res.zw; vec3 p=dao_view_pos(uv,z); vec3 v=normalize(-p); p+=n*(dao.radius.z*z);
  float r=min(dao.radius.x,z*dao.radius.y), pr=r/dao_pixel_size(z); int pat=dao_pattern(px); float a0=(float(pat)+.5)/16., j=fract(float(pat*7)/16.+1./32.); float vis=0.;
  for(int s=0;s<VB_SLICES;s++){ float phi=(float(s)+a0)*3.14159265/float(VB_SLICES); vec2 dir=vec2(cos(phi),sin(phi)); vec3 dv=vec3(dir.x,-dir.y,0);
    vec3 od=normalize(dv-dot(dv,v)*v), ax=cross(od,v), pn=n-ax*dot(n,ax); float pl=length(pn), nn=sign(dot(od,pn))*acos(clamp(dot(pn,v)/max(pl,1e-6),0.,1.));
    float lo=nn-1.57079633, hi=nn+1.57079633, A=vb_measure(max(lo,-3.14159),nn), B=vb_measure(min(hi,3.14159),nn); uint m=0u;
    for(int side=0;side<2;side++) for(int i=0;i<VB_STEPS;i++){ float t=(float(i)+fract(j+float(i)*.618034+float(s)*.38))/float(VB_STEPS); t=t*t*pr+1.3; vec2 o=round(dir*(side==0?t:-t))*dao.ao_res.zw, suv=uv+o; if(any(lessThan(suv,vec2(0)))||any(greaterThanEqual(suv,vec2(1))))continue;
      float sz=dao_unpack_depth(textureLod(u_packed,suv,max(log2(t)-3.3,0.)).r); if(sz<=0.)continue; vec3 q=dao_view_pos(suv,sz),d=q-p; if(dot(d,d)>r*r)continue; vec3 b=d-v*u_thick;
      vec2 th=vec2(atan(dot(d,od),dot(d,v)),atan(dot(b,od),dot(b,v))); th=clamp(vec2(min(th.x,th.y),max(th.x,th.y)),lo,hi);
      vec2 f=(vec2(vb_measure(th.x,nn),vb_measure(th.y,nn))-A)/max(B-A,1e-5); int i0=int(round(clamp(f.x,0.,1.)*32.)), i1=int(round(clamp(f.y,0.,1.)*32.)); if(i1>i0){ int c=i1-i0; m|=(c>=32?0xFFFFFFFFu:((1u<<uint(c))-1u))<<uint(i0); } }
    vis+=pl*(B-A)*(1.-float(bitCount(m))/32.); }
  return vec2(min(vis/float(VB_SLICES),1.),1.); }
`;
