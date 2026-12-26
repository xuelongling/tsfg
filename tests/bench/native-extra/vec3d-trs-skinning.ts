// SPDX-License-Identifier: MIT
// @bench-id: vec3d-trs-skinning
// @bench-suite: game
// @bench-category: game
// @bench-default-inner: 64
// @bench-fuel: 500000000

@no_alloc
@no_gc
function stepHierarchy(joints: i32, stepIdx: i32): i32 {
  const angleBase: f32 = toF32(stepIdx) * toF32(0.03125);
  const qAxis: Quatf = quatfFromAxisAngle(vec3f(toF32(0.0), toF32(1.0), toF32(0.0)), angleBase);
  const qStep: Quatf = quatMul(quatfIdentity(), qAxis);
  const parentTrs: Mat4f = mat4fTRS(
    vec3f(toF32(1.25), toF32(-0.5), toF32(2.0)),
    qStep,
    vec3f(toF32(1.0), toF32(1.0), toF32(1.0))
  );
  let acc: Vec3f = vec3f(toF32(0.0), toF32(0.0), toF32(0.0));

  for (let i: i32 = 0; i < joints; i = i + 1) {
    const fi: f32 = toF32(i) * toF32(0.00390625);
    const localPos: Vec3f = vec3f(fi, fi * toF32(0.5), toF32(1.0) - fi);
    const rotPos: Vec3f = quatRotateVec3(qStep, localPos);
    const localMat: Mat4f = mat4fTRS(
      rotPos,
      qStep,
      vec3f(toF32(1.0), toF32(1.0), toF32(1.0))
    );
    const worldMat: Mat4f = mat4Mul(parentTrs, localMat);
    const p4: Vec4f = mat4TransformVec4(worldMat, vec4f(localPos.x, localPos.y, localPos.z, toF32(1.0)));
    acc = vecAdd(acc, vec3f(p4.x, p4.y, p4.z));
  }
  return toI32(acc.x * toF32(16.0)) ^ toI32(acc.y * toF32(16.0)) ^ toI32(acc.z * toF32(16.0));
}

export function main(inner: i32): i32 {
  const steps: i32 = inner > 0 ? inner : 64;
  let chk: i32 = 0;
  for (let s: i32 = 0; s < steps; s = s + 1) {
    chk = wrapI32(chk * 31) ^ stepHierarchy(1024, s);
  }
  return chk;
}
