/** One CustomLayerInterface per owning MapLibre style; geometry uses the same
 * Mercator particle segments as the native app. No geojson-vt/source rebuild. */
export function createWind(map, id) {
  const vertex = `#version 300 es
  precision highp float;
  layout(location=0) in vec2 corner;
  layout(location=1) in vec4 segment;
  layout(location=2) in vec2 opacity;
  uniform mat4 matrix;
  uniform vec2 screen;
  uniform float radius;
  out float alpha;
  out float side;
  void main(){
    vec4 a=matrix*vec4(segment.xy,0.,1.), b=matrix*vec4(segment.zw,0.,1.);
    vec2 delta=(b.xy/b.w-a.xy/a.w)*screen;
    vec2 normal=vec2(-delta.y,delta.x)/max(length(delta),0.00001);
    vec4 pos=mix(a,b,corner.x);
    pos.xy+=normal*corner.y*radius*2./screen*pos.w;
    gl_Position=pos; alpha=mix(opacity.x,opacity.y,corner.x); side=corner.y;
  }`;
  const fragment=`#version 300 es
  precision highp float;
  in float alpha; in float side; out vec4 color;
  void main(){float a=alpha*max(0.,1.-abs(side));color=vec4(vec3(244.,251.,255.)/255.*a,a);}`;
  let program, vao, corners, buffer, matrixLoc, screenLoc, radiusLoc;
  let segments=new Float32Array(0), used=0, dirty=false, originX=0, originY=0, submitCenterX=0;
  let disposed=false, attached=false, visible=false;
  const matrix=new Float32Array(16);
  function shader(gl,type,source) {
    const s=gl.createShader(type);gl.shaderSource(s,source);gl.compileShader(s);
    if(!gl.getShaderParameter(s,gl.COMPILE_STATUS)){const e=gl.getShaderInfoLog(s);gl.deleteShader(s);throw Error(e);}
    return s;
  }
  function free(gl) {
    if(vao)gl.deleteVertexArray(vao);if(corners)gl.deleteBuffer(corners);
    if(buffer)gl.deleteBuffer(buffer);if(program)gl.deleteProgram(program);
    vao=corners=buffer=program=null;attached=false;
  }
  const layer={
    id,type:'custom',renderingMode:'2d',
    onAdd(_map,gl){
      const oldVao=gl.getParameter(gl.VERTEX_ARRAY_BINDING),oldBuffer=gl.getParameter(gl.ARRAY_BUFFER_BINDING);
      let v,f;
      try{
        v=shader(gl,gl.VERTEX_SHADER,vertex);f=shader(gl,gl.FRAGMENT_SHADER,fragment);
        program=gl.createProgram();gl.attachShader(program,v);gl.attachShader(program,f);gl.linkProgram(program);
        if(!gl.getProgramParameter(program,gl.LINK_STATUS))throw Error(gl.getProgramInfoLog(program));
        matrixLoc=gl.getUniformLocation(program,'matrix');screenLoc=gl.getUniformLocation(program,'screen');
        radiusLoc=gl.getUniformLocation(program,'radius');vao=gl.createVertexArray();gl.bindVertexArray(vao);
        corners=gl.createBuffer();gl.bindBuffer(gl.ARRAY_BUFFER,corners);
        gl.bufferData(gl.ARRAY_BUFFER,new Float32Array([0,-1,1,-1,0,1,0,1,1,-1,1,1]),gl.STATIC_DRAW);
        gl.enableVertexAttribArray(0);gl.vertexAttribPointer(0,2,gl.FLOAT,false,0,0);
        buffer=gl.createBuffer();gl.bindBuffer(gl.ARRAY_BUFFER,buffer);
        gl.enableVertexAttribArray(1);gl.vertexAttribPointer(1,4,gl.FLOAT,false,24,0);gl.vertexAttribDivisor(1,1);
        gl.enableVertexAttribArray(2);gl.vertexAttribPointer(2,2,gl.FLOAT,false,24,16);gl.vertexAttribDivisor(2,1);
        attached=true;dirty=true;
      }catch(e){free(gl);throw e;}finally{
        if(v)gl.deleteShader(v);if(f)gl.deleteShader(f);gl.bindVertexArray(oldVao);gl.bindBuffer(gl.ARRAY_BUFFER,oldBuffer);
      }
    },
    onRemove(_map,gl){free(gl);},
    render(gl,input){
      if(!attached||!visible||!used)return;
      const m=input.defaultProjectionData.mainMatrix;
      // Accumulate the large world translation in double precision before
      // converting to floats. High zoom otherwise causes visible subpixel drift.
      const center=(map.getCenter().lng+180)/360;
      const x=originX+Math.round(center-submitCenterX);
      matrix.set(m); for(let j=0;j<4;j++)matrix[12+j]=m[j]*x+m[4+j]*originY+m[12+j];
      const oldVao=gl.getParameter(gl.VERTEX_ARRAY_BINDING),oldBuffer=gl.getParameter(gl.ARRAY_BUFFER_BINDING);
      const oldProgram=gl.getParameter(gl.CURRENT_PROGRAM);
      gl.bindVertexArray(vao);
      if(dirty){gl.bindBuffer(gl.ARRAY_BUFFER,buffer);gl.bufferData(gl.ARRAY_BUFFER,segments,gl.DYNAMIC_DRAW);dirty=false;}
      gl.useProgram(program);gl.uniformMatrix4fv(matrixLoc,false,matrix);
      gl.uniform2f(screenLoc,gl.drawingBufferWidth,gl.drawingBufferHeight);
      gl.uniform1f(radiusLoc,1.2*gl.drawingBufferWidth/Math.max(1,map.getCanvas().clientWidth));
      gl.drawArraysInstanced(gl.TRIANGLES,0,6,used/6);
      gl.bindVertexArray(oldVao);gl.bindBuffer(gl.ARRAY_BUFFER,oldBuffer);gl.useProgram(oldProgram);
    }
  };
  return {
    mount(below){map.addLayer(layer,below??undefined);},
    submit(frame,sourceCenter){
      if(!attached||disposed||!visible)return;
      used=frame.length;
      if(used){
        // The solver already placed each particle in a particular world copy.
        // Preserve that relative placement even for multi-world viewports;
        // remember the whole map's world at upload, not the first particle's.
        const center=(map.getCenter().lng+180)/360;
        submitCenterX=center;
        originX=frame[0]+Math.round(center-sourceCenter);originY=frame[1];
        const sourceOriginX=frame[0];
        if(segments.length<used)segments=new Float32Array(Math.max(used,Math.min(2880*6,used*2)));
        for(let i=0;i<used;i+=6){segments[i]=frame[i]-sourceOriginX;segments[i+1]=frame[i+1]-originY;
          segments[i+2]=frame[i+2]-sourceOriginX;segments[i+3]=frame[i+3]-originY;
          segments[i+4]=frame[i+4]/255;segments[i+5]=frame[i+5]/255;}
      }
      dirty=true;map.triggerRepaint();
    },
    visible(v){if(disposed||v===visible)return;visible=v;if(!v)used=0;if(attached)map.triggerRepaint();},
    remove(){disposed=true;used=0;if(attached&&map.getLayer(id))map.removeLayer(id);}
  };
}
