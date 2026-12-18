(ns gaming.render.meshes-js
  "Procedural 3D Mesh Library, Matrix Math & Zero-Asset WebAudio Synth (JS module
   emitted cleanly by Eidolon's WebGL2 renderer).")

(def math-and-meshes-js
  "
// ── Compact Mat4 / Vec3 Math ────────────────────────────────────────────────
const M4 = {
  id() { const m=new Float32Array(16); m[0]=m[5]=m[10]=m[15]=1; return m; },
  mul(a,b) {
    const o=new Float32Array(16);
    for(let c=0;c<4;c++) for(let r=0;r<4;r++)
      o[c*4+r]=a[r]*b[c*4]+a[4+r]*b[c*4+1]+a[8+r]*b[c*4+2]+a[12+r]*b[c*4+3];
    return o;
  },
  persp(fov,asp,n,f) {
    const t=1/Math.tan(fov*0.5), nf=1/(n-f), m=new Float32Array(16);
    m[0]=t/asp; m[5]=t; m[10]=(f+n)*nf; m[11]=-1; m[14]=2*f*n*nf; return m;
  },
  ortho(l,r,b,t,n,f) {
    const m=new Float32Array(16);
    m[0]=2/(r-l); m[5]=2/(t-b); m[10]=-2/(f-n);
    m[12]=-(r+l)/(r-l); m[13]=-(t+b)/(t-b); m[14]=-(f+n)/(f-n); m[15]=1;
    return m;
  },
  lookAt(e,t,u) {
    let zx=e[0]-t[0], zy=e[1]-t[1], zz=e[2]-t[2];
    let zl=Math.hypot(zx,zy,zz)||1; zx/=zl; zy/=zl; zz/=zl;
    let xx=u[1]*zz-u[2]*zy, xy=u[2]*zx-u[0]*zz, xz=u[0]*zy-u[1]*zx;
    let xl=Math.hypot(xx,xy,xz)||1; xx/=xl; xy/=xl; xz/=xl;
    let yx=zy*xz-zz*xy, yy=zz*xx-zx*xz, yz=zx*xy-zy*xx;
    const m=new Float32Array(16);
    m[0]=xx; m[4]=xy; m[8]=xz;  m[12]=-(xx*e[0]+xy*e[1]+xz*e[2]);
    m[1]=yx; m[5]=yy; m[9]=yz;  m[13]=-(yx*e[0]+yy*e[1]+yz*e[2]);
    m[2]=zx; m[6]=zy; m[10]=zz; m[14]=-(zx*e[0]+zy*e[1]+zz*e[2]);
    m[15]=1; return m;
  },
  trs(tx,ty,tz,rx,ry,rz,sx,sy,sz) {
    const cx=Math.cos(rx),sxr=Math.sin(rx), cy=Math.cos(ry),syr=Math.sin(ry), cz=Math.cos(rz),szr=Math.sin(rz);
    const m=new Float32Array(16);
    m[0]=(cy*cz)*sx;                 m[1]=(cy*szr)*sx;                m[2]=(-syr)*sx;
    m[4]=(sxr*syr*cz-cx*szr)*sy;     m[5]=(sxr*syr*szr+cx*cz)*sy;     m[6]=(sxr*cy)*sy;
    m[8]=(cx*syr*cz+sxr*szr)*sz;     m[9]=(cx*syr*szr-sxr*cz)*sz;     m[10]=(cx*cy)*sz;
    m[12]=tx; m[13]=ty; m[14]=tz; m[15]=1;
    return m;
  },
  inv(a) {
    const out=new Float32Array(16);
    const a00=a[0],a01=a[1],a02=a[2],a03=a[3], a10=a[4],a11=a[5],a12=a[6],a13=a[7],
          a20=a[8],a21=a[9],a22=a[10],a23=a[11], a30=a[12],a31=a[13],a32=a[14],a33=a[15];
    const b00=a00*a11-a01*a10, b01=a00*a12-a02*a10, b02=a00*a13-a03*a10,
          b03=a01*a12-a02*a11, b04=a01*a13-a03*a11, b05=a02*a13-a03*a12,
          b06=a20*a31-a21*a30, b07=a20*a32-a22*a30, b08=a20*a33-a23*a30,
          b09=a21*a32-a22*a31, b10=a21*a33-a23*a31, b11=a22*a33-a23*a32;
    let det=b00*b11-b01*b10+b02*b09+b03*b08-b04*b07+b05*b06;
    if(!det) return M4.id(); det=1/det;
    out[0]=(a11*b11-a12*b10+a13*b09)*det; out[1]=(a02*b10-a01*b11-a03*b09)*det;
    out[2]=(a31*b05-a32*b04+a33*b03)*det; out[3]=(a22*b04-a21*b05-a23*b03)*det;
    out[4]=(a12*b08-a10*b11-a13*b07)*det; out[5]=(a00*b11-a02*b08+a03*b07)*det;
    out[6]=(a32*b02-a30*b05-a33*b01)*det; out[7]=(a20*b05-a22*b02+a23*b01)*det;
    out[8]=(a10*b10-a11*b08+a13*b06)*det; out[9]=(a01*b08-a00*b10-a03*b06)*det;
    out[10]=(a30*b04-a31*b02+a33*b00)*det; out[11]=(a21*b02-a20*b04-a23*b00)*det;
    out[12]=(a11*b07-a10*b09-a12*b06)*det; out[13]=(a00*b09-a01*b07+a02*b06)*det;
    out[14]=(a31*b01-a30*b03-a32*b00)*det; out[15]=(a20*b03-a21*b01+a22*b00)*det;
    return out;
  }
};

// ── Procedural Indexed 3D Mesh Builder ──────────────────────────────────────
class MeshBuilder {
  constructor() { this.pos=[]; this.norm=[]; this.col=[]; this.idx=[]; }
  addTri(a,b,c, col) {
    const ux=b[0]-a[0], uy=b[1]-a[1], uz=b[2]-a[2];
    const vx=c[0]-a[0], vy=c[1]-a[1], vz=c[2]-a[2];
    let nx=uy*vz-uz*vy, ny=uz*vx-ux*vz, nz=ux*vy-uy*vx;
    const l=Math.hypot(nx,ny,nz)||1; nx/=l; ny/=l; nz/=l;
    const base=this.pos.length/3;
    for(const p of [a,b,c]) {
      this.pos.push(p[0],p[1],p[2]);
      this.norm.push(nx,ny,nz);
      this.col.push(col[0],col[1],col[2]);
    }
    this.idx.push(base, base+1, base+2);
  }
  addQuad(a,b,c,d, col) { this.addTri(a,b,c,col); this.addTri(a,c,d,col); }
  addBox(cx,cy,cz, sx,sy,sz, colTop, colSide=null) {
    const cs=colSide||[colTop[0]*0.82, colTop[1]*0.80, colTop[2]*0.78];
    const cb=[cs[0]*0.72, cs[1]*0.72, cs[2]*0.75];
    const x0=cx-sx*0.5, x1=cx+sx*0.5, y0=cy-sy*0.5, y1=cy+sy*0.5, z0=cz-sz*0.5, z1=cz+sz*0.5;
    this.addQuad([x0,y1,z1],[x1,y1,z1],[x1,y1,z0],[x0,y1,z0], colTop); // top
    this.addQuad([x0,y0,z0],[x1,y0,z0],[x1,y0,z1],[x0,y0,z1], cb);     // bottom
    this.addQuad([x0,y0,z1],[x1,y0,z1],[x1,y1,z1],[x0,y1,z1], cs);     // +z
    this.addQuad([x1,y0,z0],[x0,y0,z0],[x0,y1,z0],[x1,y1,z0], cs);     // -z
    this.addQuad([x1,y0,z1],[x1,y0,z0],[x1,y1,z0],[x1,y1,z1], cs);     // +x
    this.addQuad([x0,y0,z0],[x0,y0,z1],[x0,y1,z1],[x0,y1,z0], cs);     // -x
  }
  // Beveled chamfered stone paver slab!
  addBevelSlab(cx,cy,cz, w,h,d, bev, colTop, colSide) {
    const hw=w*0.5, hd=d*0.5, bw=hw-bev, bd=hd-bev, y0=cy, y1=cy+h-bev, y2=cy+h;
    const cs=colSide||[colTop[0]*0.78, colTop[1]*0.76, colTop[2]*0.74];
    const ctBev=[colTop[0]*0.92, colTop[1]*0.90, colTop[2]*0.88];
    // Top face
    this.addQuad([cx-bw,y2,cz+bd],[cx+bw,y2,cz+bd],[cx+bw,y2,cz-bd],[cx-bw,y2,cz-bd], colTop);
    // 4 bevel slopes
    this.addQuad([cx-hw,y1,cz+hd],[cx+hw,y1,cz+hd],[cx+bw,y2,cz+bd],[cx-bw,y2,cz+bd], ctBev);
    this.addQuad([cx+hw,y1,cz-hd],[cx-hw,y1,cz-hd],[cx-bw,y2,cz-bd],[cx+bw,y2,cz-bd], ctBev);
    this.addQuad([cx+hw,y1,cz+hd],[cx+hw,y1,cz-hd],[cx+bw,y2,cz-bd],[cx+bw,y2,cz+bd], ctBev);
    this.addQuad([cx-hw,y1,cz-hd],[cx-hw,y1,cz+hd],[cx-bw,y2,cz+bd],[cx-bw,y2,cz-bd], ctBev);
    // 4 vertical sides
    this.addQuad([cx-hw,y0,cz+hd],[cx+hw,y0,cz+hd],[cx+hw,y1,cz+hd],[cx-hw,y1,cz+hd], cs);
    this.addQuad([cx+hw,y0,cz-hd],[cx-hw,y0,cz-hd],[cx-hw,y1,cz-hd],[cx+hw,y1,cz-hd], cs);
    this.addQuad([cx+hw,y0,cz+hd],[cx+hw,y0,cz-hd],[cx+hw,y1,cz-hd],[cx+hw,y1,cz+hd], cs);
    this.addQuad([cx-hw,y0,cz-hd],[cx-hw,y0,cz+hd],[cx-hw,y1,cz+hd],[cx-hw,y1,cz-hd], cs);
  }
  // Tapered prism/cylinder/cone
  addFrustum(cx,y0,cz, r0, r1, h, segs, colTop, colSide, rot0=0) {
    const cs=colSide||colTop, y1=y0+h;
    for(let i=0;i<segs;i++) {
      const a0=rot0+(i/segs)*Math.PI*2, a1=rot0+((i+1)/segs)*Math.PI*2;
      const c0=Math.cos(a0), s0=Math.sin(a0), c1=Math.cos(a1), s1=Math.sin(a1);
      const p00=[cx+c0*r0,y0,cz+s0*r0], p10=[cx+c1*r0,y0,cz+s1*r0];
      const p01=[cx+c0*r1,y1,cz+s0*r1], p11=[cx+c1*r1,y1,cz+s1*r1];
      if(r1>0.001 && r0>0.001) this.addQuad(p00,p10,p11,p01, cs);
      else if(r1<=0.001) this.addTri(p00,p10,[cx,y1,cz], cs);
      else this.addTri([cx,y0,cz],p11,p01, cs);
      if(r1>0.001) this.addTri([cx,y1,cz], p01, p11, colTop);
      if(r0>0.001) this.addTri([cx,y0,cz], p10, p00, [cs[0]*0.65,cs[1]*0.65,cs[2]*0.70]);
    }
  }
  // Faceted low-poly sphere / foliage puff / cloud puff
  addGeoSphere(cx,cy,cz, rx,ry,rz, col, rings=5, segs=8, jitter=0.0) {
    const pts=[];
    for(let r=0;r<=rings;r++) {
      const phi=(r/rings)*Math.PI;
      const row=[];
      for(let s=0;s<=segs;s++) {
        const th=(s/segs)*Math.PI*2;
        const j=1.0+jitter*Math.sin(r*5.3+s*7.1)*0.07;
        row.push([
          cx+Math.sin(phi)*Math.cos(th)*rx*j,
          cy+Math.cos(phi)*ry*j,
          cz+Math.sin(phi)*Math.sin(th)*rz*j
        ]);
      }
      pts.push(row);
    }
    for(let r=0;r<rings;r++) {
      for(let s=0;s<segs;s++) {
        const a=pts[r][s], b=pts[r+1][s], c=pts[r+1][s+1], d=pts[r][s+1];
        const shade=0.86+0.18*(1.0-r/rings);
        const cc=[col[0]*shade, col[1]*shade, col[2]*shade];
        if(r>0) this.addTri(a,b,d,cc);
        if(r<rings-1) this.addTri(b,c,d,cc);
      }
    }
  }
  // Torus ring (astrolabe / echo halo / switch rune)
  addTorus(cx,cy,cz, R, r, segs=24, sides=8, col) {
    const ring=[];
    for(let i=0;i<=segs;i++) {
      const a=(i/segs)*Math.PI*2, ca=Math.cos(a), sa=Math.sin(a);
      const loop=[];
      for(let j=0;j<=sides;j++) {
        const b=(j/sides)*Math.PI*2, cb=Math.cos(b), sb=Math.sin(b);
        const rr=R+cb*r;
        loop.push([cx+ca*rr, cy+sb*r, cz+sa*rr]);
      }
      ring.push(loop);
    }
    for(let i=0;i<segs;i++)
      for(let j=0;j<sides;j++)
        this.addQuad(ring[i][j], ring[i+1][j], ring[i+1][j+1], ring[i][j+1], col);
  }
  upload(gl) {
    const vao=gl.createVertexArray();
    gl.bindVertexArray(vao);
    const makeBuf=(loc,arr)=>{
      const b=gl.createBuffer(); gl.bindBuffer(gl.ARRAY_BUFFER,b);
      gl.bufferData(gl.ARRAY_BUFFER, new Float32Array(arr), gl.STATIC_DRAW);
      gl.enableVertexAttribArray(loc); gl.vertexAttribPointer(loc,3,gl.FLOAT,false,0,0);
      return b;
    };
    const b0=makeBuf(0,this.pos), b1=makeBuf(1,this.norm), b2=makeBuf(2,this.col);
    const ib=gl.createBuffer(); gl.bindBuffer(gl.ELEMENT_ARRAY_BUFFER,ib);
    const use32=(this.pos.length/3)>65000;
    gl.bufferData(gl.ELEMENT_ARRAY_BUFFER, use32?new Uint32Array(this.idx):new Uint16Array(this.idx), gl.STATIC_DRAW);
    gl.bindVertexArray(null);
    return {vao, count:this.idx.length, type:use32?gl.UNSIGNED_INT:gl.UNSIGNED_SHORT, bufs:[b0,b1,b2,ib]};
  }
}

function buildPilgrimMesh(gl, cloak=[0.18,0.28,0.52], hat=[0.24,0.34,0.62], trim=[0.96,0.78,0.34]) {
  const mb=new MeshBuilder();
  const ivory=[0.96,0.92,0.84];
  mb.addFrustum(0,0.02,0, 0.24,0.13,0.48, 10, cloak, cloak); // flowing robe
  mb.addFrustum(0,0.44,0, 0.16,0.19,0.10, 10, trim, trim);   // golden mantle
  mb.addGeoSphere(0,0.62,0, 0.13,0.13,0.13, ivory, 4,8);    // head
  mb.addFrustum(0,0.69,0, 0.24,0.02,0.26, 10, hat, hat);    // pointed traveler hat
  mb.addTorus(0,0.70,0, 0.17,0.022, 14,6, trim);            // gold hat band
  mb.addBox(0.11,0.63,0.045, 0.04,0.03,0.03, [1.5,1.2,0.5]);
  mb.addBox(0.11,0.63,-0.045, 0.04,0.03,0.03, [1.5,1.2,0.5]);
  return mb.upload(gl);
}

// ── Reusable Dynamic Prop Meshes ────────────────────────────────────────────
function buildPropMeshes(gl) {
  const M={};
  // 1. Pilgrim Hero Cloak Skins (Unlockable via Solar Mastery Stars — CD4 Ownership!)
  M.cloaks = {
    indigo:  buildPilgrimMesh(gl, [0.16,0.26,0.54], [0.22,0.32,0.64], [0.96,0.78,0.34]),
    sakura:  buildPilgrimMesh(gl, [0.84,0.32,0.52], [0.94,0.52,0.66], [1.00,0.88,0.56]),
    crimson: buildPilgrimMesh(gl, [0.68,0.16,0.14], [0.82,0.28,0.14], [0.98,0.76,0.28]),
    jade:    buildPilgrimMesh(gl, [0.10,0.48,0.42], [0.18,0.66,0.56], [0.82,0.96,0.78]),
    solar:   buildPilgrimMesh(gl, [0.96,0.94,0.88], [0.98,0.82,0.34], [1.00,0.88,0.42])
  };
  M.pilgrim = M.cloaks.indigo;
  // Grounded contact shadow disc for crisp depth readability
  { const mb=new MeshBuilder(); mb.addFrustum(0,0.008,0, 0.30,0.30,0.006, 12, [0.05,0.06,0.10],[0.05,0.06,0.10]); M.shadowDisc=mb.upload(gl); }
  // Sun-Portal Amethyst-Gold Vortex Ring & Core
  { const mb=new MeshBuilder(); mb.addTorus(0,0.55,0, 0.38,0.045, 24,8, [0.92,0.76,0.34]); M.portalRing=mb.upload(gl); }
  { const mb=new MeshBuilder(); mb.addTorus(0,0.55,0, 0.26,0.032, 20,6, [0.78,0.32,1.0]); M.portalInner=mb.upload(gl); }
  { const mb=new MeshBuilder(); mb.addGeoSphere(0,0.55,0, 0.14,0.24,0.14, [1.2,0.52,1.9], 4,8); M.portalCore=mb.upload(gl); }
  // Wind-Slipstream Glowing Chevron Pad
  {
    const mb=new MeshBuilder();
    const c=[0.32,1.15,1.25];
    mb.addBox(-0.14,0.03, 0.14, 0.24,0.03,0.08, c);
    mb.addBox(-0.14,0.03,-0.14, 0.24,0.03,0.08, c);
    mb.addBox( 0.08,0.03, 0.00, 0.16,0.03,0.10, [1.1,0.95,0.45]);
    M.windPad=mb.upload(gl);
  }
  // 2. Golden Scarf Segment
  { const mb=new MeshBuilder(); mb.addBox(0,0,0, 0.16,0.035,0.11, [1.0,0.82,0.34],[0.92,0.65,0.22]); M.scarf=mb.upload(gl); }
  // 3. Sun-Core Goal (Sacred crystal octahedron + two astrolabe rings)
  {
    const mb=new MeshBuilder();
    mb.addFrustum(0,0.0,0, 0.24,0.001,0.34, 4, [1.4,1.08,0.36],[1.3,0.92,0.26]);
    mb.addFrustum(0,-0.34,0, 0.001,0.24,0.34, 4, [1.4,1.08,0.36],[1.1,0.75,0.22]);
    M.sunCore=mb.upload(gl);
  }
  { const mb=new MeshBuilder(); mb.addTorus(0,0,0, 0.42,0.026, 28,8, [1.0,0.84,0.38]); M.ringA=mb.upload(gl); }
  { const mb=new MeshBuilder(); mb.addTorus(0,0,0, 0.56,0.020, 28,8, [0.95,0.76,0.32]); M.ringB=mb.upload(gl); }
  // 4. Sun-Switch Plate & Rune Ring
  {
    const mb=new MeshBuilder();
    mb.addFrustum(0,0.0,0, 0.36,0.32,0.08, 8, [0.85,0.76,0.56],[0.52,0.46,0.38]);
    M.switchPlate=mb.upload(gl);
  }
  { const mb=new MeshBuilder(); mb.addTorus(0,0.09,0, 0.36,0.028, 20,6, [1.0,1.0,1.0]); M.switchRing=mb.upload(gl); }
  // 5. Sun-Gate Frame & Energy Bars
  {
    const mb=new MeshBuilder();
    const st=[0.86,0.78,0.64], gd=[0.94,0.76,0.32];
    mb.addBox(-0.42,0.62,0, 0.16,1.24,0.24, st);
    mb.addBox( 0.42,0.62,0, 0.16,1.24,0.24, st);
    mb.addBox(0,1.28,0, 1.04,0.18,0.28, gd, st);
    M.gateFrame=mb.upload(gl);
  }
  {
    const mb=new MeshBuilder();
    for(const bx of [-0.24,-0.08,0.08,0.24]) mb.addBox(bx,0.60,0, 0.06,1.16,0.06, [1.0,0.84,0.35]);
    M.gateBars=mb.upload(gl);
  }
  // 6. Energy Bridge Slab
  {
    const mb=new MeshBuilder();
    mb.addBevelSlab(0,-0.14,0, 0.92,0.16,0.92, 0.04, [1.0,0.88,0.48],[0.35,0.82,0.98]);
    M.bridgeSlab=mb.upload(gl);
  }
  // 7. Floating Sun-Key
  {
    const mb=new MeshBuilder();
    const g=[1.05,0.86,0.34];
    mb.addTorus(0,0.18,0, 0.13,0.032, 16,6, g);
    mb.addBox(0,-0.06,0, 0.05,0.32,0.05, g);
    mb.addBox(0.08,-0.14,0, 0.11,0.045,0.045, g);
    mb.addBox(0.06,-0.22,0, 0.08,0.045,0.045, g);
    M.sunKey=mb.upload(gl);
  }
  // 8. Locked Vault Doors (Left & Right leaves)
  {
    const mb=new MeshBuilder();
    mb.addBox(0.22,0.62,0, 0.44,1.24,0.16, [0.46,0.36,0.28],[0.36,0.28,0.22]);
    mb.addBox(0.22,0.62,0.09, 0.30,0.90,0.04, [0.95,0.76,0.32]);
    mb.addBox(0.22,0.62,-0.09, 0.30,0.90,0.04, [0.95,0.76,0.32]);
    M.vaultLeaf=mb.upload(gl);
  }
  // 9. Ancient Sentinel Obelisk
  {
    const mb=new MeshBuilder();
    const obs=[0.18,0.16,0.22], gold=[0.90,0.68,0.28];
    mb.addFrustum(0,0.0,0, 0.36,0.26,0.30, 6, gold, obs);
    mb.addFrustum(0,0.34,0, 0.24,0.14,0.95, 6, obs, obs);
    mb.addFrustum(0,1.29,0, 0.14,0.001,0.28, 6, gold, gold);
    M.sentinelBody=mb.upload(gl);
  }
  {
    const mb=new MeshBuilder();
    mb.addGeoSphere(0,0,0, 0.16,0.16,0.16, [1.8,0.25,0.28], 4,8);
    M.sentinelEye=mb.upload(gl);
  }
  // 10. Unit Cylinder / Beam & Particle Octahedron
  { const mb=new MeshBuilder(); mb.addBox(0.5,0,0, 1.0,1.0,1.0, [1,1,1]); M.beam=mb.upload(gl); }
  {
    const mb=new MeshBuilder();
    mb.addFrustum(0,0,0, 0.5,0.001,0.5, 4, [1,1,1],[1,1,1]);
    mb.addFrustum(0,-0.5,0, 0.001,0.5,0.5, 4, [1,1,1],[1,1,1]);
    M.particle=mb.upload(gl);
  }
  // 11. Distant Floating Sky Spire & Soft Cloud Puff
  {
    const mb=new MeshBuilder();
    mb.addFrustum(0,0,0, 1.0,0.78,0.5, 6, [0.76,0.70,0.64],[0.46,0.40,0.42]);
    mb.addFrustum(0,-2.6,0, 0.05,1.0,2.6, 6, [0.46,0.40,0.42],[0.36,0.32,0.38]);
    mb.addBox(0,0.95,0, 0.42,1.1,0.42, [0.82,0.74,0.62],[0.62,0.55,0.50]);
    M.spire=mb.upload(gl);
  }
  {
    const mb=new MeshBuilder();
    const c=[1.0,0.96,0.92];
    mb.addGeoSphere(0,0,0, 1.0,0.45,0.8, c, 4,7);
    mb.addGeoSphere(0.75,-0.08,0.2, 0.72,0.35,0.62, c, 3,6);
    mb.addGeoSphere(-0.7,-0.1,-0.15, 0.68,0.34,0.58, c, 3,6);
    M.cloud=mb.upload(gl);
  }
  return M;
}

// ── Zero-Asset Procedural WebAudio Synth ────────────────────────────────────
class SoundSynth {
  constructor() { this.ctx=null; this.muted=false; }
  unlock() {
    if(this.muted) return;
    if(!this.ctx) {
      const AC=window.AudioContext||window.webkitAudioContext;
      if(AC) this.ctx=new AC();
    }
    if(this.ctx && this.ctx.state==='suspended') this.ctx.resume().catch(()=>{});
  }
  tone(freq, dur, type='sine', vol=0.12, delay=0, slide=null) {
    if(this.muted || !this.ctx) return;
    const t=this.ctx.currentTime+delay;
    const o=this.ctx.createOscillator(), g=this.ctx.createGain();
    o.type=type; o.frequency.setValueAtTime(freq,t);
    if(slide) o.frequency.exponentialRampToValueAtTime(slide, t+dur);
    g.gain.setValueAtTime(0.0001, t);
    g.gain.exponentialRampToValueAtTime(vol, t+0.015);
    g.gain.exponentialRampToValueAtTime(0.0001, t+dur);
    o.connect(g); g.connect(this.ctx.destination);
    o.start(t); o.stop(t+dur+0.02);
  }
  playRewind() {
    // Ethereal pentatonic golden harp rewind sweep!
    const notes=[523.25, 587.33, 659.25, 783.99, 1046.5, 1318.5];
    notes.forEach((f,i)=> this.tone(f, 0.42, 'triangle', 0.09, i*0.042));
  }
  playSwitch() { this.tone(440, 0.25, 'sine', 0.11, 0, 660); this.tone(880, 0.32, 'triangle', 0.07, 0.04); }
  playKey()    { [659.25, 880, 1318.5].forEach((f,i)=>this.tone(f, 0.36, 'sine', 0.10, i*0.055)); }
  playVault()  { this.tone(180, 0.38, 'sawtooth', 0.06, 0, 95); this.tone(523.25, 0.45, 'triangle', 0.09, 0.08); }
  playDash()   { this.tone(260, 0.14, 'triangle', 0.07, 0, 520); }
  playWind()   { this.tone(392, 0.24, 'sine', 0.08, 0, 880); this.tone(587, 0.20, 'triangle', 0.05, 0.03, 1174); }
  playPortal() { [587.33, 880, 1174.66, 1567.98].forEach((f,i)=>this.tone(f, 0.28, 'sine', 0.08, i*0.032)); }
  playUndo()   { this.tone(523.25, 0.18, 'triangle', 0.08, 0, 329.63); }
  playLaserHit(){ this.tone(220, 0.28, 'sawtooth', 0.11, 0, 72); this.tone(140, 0.32, 'square', 0.05, 0.02, 55); }
  playVictory(){
    [523.25, 659.25, 783.99, 987.77, 1174.66, 1567.98].forEach((f,i)=>
      this.tone(f, 0.85, 'triangle', 0.10, i*0.07));
  }
}
")
