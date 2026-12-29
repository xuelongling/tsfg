// SPDX-License-Identifier: MIT
// Idiomatic zero-allocation Float32Array implementation of vec3d-trs-skinning.
// Compatible with Node.js V8 (JIT / --jitless), Bun JSC, and QuickJS (harness-node/harness-qjs).

const f = Math.fround;
const parentTrs = new Float32Array(16);
const localMat = new Float32Array(16);
const worldMat = new Float32Array(16);

function writeMat4Trs(out, tx, ty, tz, qx, qy, qz, qw) {
  const x2 = f(qx + qx), y2 = f(qy + qy), z2 = f(qz + qz);
  const xx = f(qx * x2), xy = f(qx * y2), xz = f(qx * z2);
  const yy = f(qy * y2), yz = f(qy * z2), zz = f(qz * z2);
  const wx = f(qw * x2), wy = f(qw * y2), wz = f(qw * z2);
  out[0] = f(1.0 - f(yy + zz));
  out[1] = f(xy + wz);
  out[2] = f(xz - wy);
  out[3] = 0.0;
  out[4] = f(xy - wz);
  out[5] = f(1.0 - f(xx + zz));
  out[6] = f(yz + wx);
  out[7] = 0.0;
  out[8] = f(xz + wy);
  out[9] = f(yz - wx);
  out[10] = f(1.0 - f(xx + yy));
  out[11] = 0.0;
  out[12] = tx;
  out[13] = ty;
  out[14] = tz;
  out[15] = 1.0;
}

function mulMat4(out, a, b) {
  for (let col = 0; col < 4; col++) {
    const off = col * 4;
    const bx = b[off], by = b[off + 1], bz = b[off + 2], bw = b[off + 3];
    for (let row = 0; row < 4; row++) {
      out[off + row] = f(
        f(f(a[row] * bx) + f(a[4 + row] * by)) +
        f(f(a[8 + row] * bz) + f(a[12 + row] * bw)),
      );
    }
  }
}

function stepHierarchy(joints, stepIdx) {
  const angleBase = f(f(stepIdx) * 0.03125);
  const half = f(angleBase * 0.5);
  const ay = f(Math.sin(half));
  const aw = f(Math.cos(half));
  // quatMul(identity, qAxis) == qAxis
  const qx = 0.0, qy = ay, qz = 0.0, qw = aw;
  writeMat4Trs(parentTrs, 1.25, -0.5, 2.0, qx, qy, qz, qw);

  let accX = 0.0, accY = 0.0, accZ = 0.0;
  for (let i = 0; i < joints; i++) {
    const fi = f(f(i) * 0.00390625);
    const lx = fi;
    const ly = f(fi * 0.5);
    const lz = f(1.0 - fi);

    const tx = f(2.0 * f(f(qy * lz) - f(qz * ly)));
    const ty = f(2.0 * f(f(qz * lx) - f(qx * lz)));
    const tz = f(2.0 * f(f(qx * ly) - f(qy * lx)));
    const rx = f(f(lx + f(qw * tx)) + f(f(qy * tz) - f(qz * ty)));
    const ry = f(f(ly + f(qw * ty)) + f(f(qz * tx) - f(qx * tz)));
    const rz = f(f(lz + f(qw * tz)) + f(f(qx * ty) - f(qy * tx)));

    writeMat4Trs(localMat, rx, ry, rz, qx, qy, qz, qw);
    mulMat4(worldMat, parentTrs, localMat);

    const px = f(
      f(f(worldMat[0] * lx) + f(worldMat[4] * ly)) +
      f(f(worldMat[8] * lz) + worldMat[12]),
    );
    const py = f(
      f(f(worldMat[1] * lx) + f(worldMat[5] * ly)) +
      f(f(worldMat[9] * lz) + worldMat[13]),
    );
    const pz = f(
      f(f(worldMat[2] * lx) + f(worldMat[6] * ly)) +
      f(f(worldMat[10] * lz) + worldMat[14]),
    );
    accX = f(accX + px);
    accY = f(accY + py);
    accZ = f(accZ + pz);
  }
  const ix = Math.trunc(f(accX * 16.0)) | 0;
  const iy = Math.trunc(f(accY * 16.0)) | 0;
  const iz = Math.trunc(f(accZ * 16.0)) | 0;
  return (ix ^ iy ^ iz) | 0;
}

export function main(inner) {
  const steps = inner > 0 ? (inner | 0) : 64;
  let chk = 0;
  for (let s = 0; s < steps; s++) {
    chk = (Math.imul(chk, 31) ^ stepHierarchy(1024, s)) | 0;
  }
  return chk | 0;
}
