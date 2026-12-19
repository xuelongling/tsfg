// SPDX-License-Identifier: MIT
// @bench-id: awfy-mandelbrot
// @bench-suite: awfy
// @bench-default-inner: 500
// @bench-fuel: 100000000

@no_alloc
@no_gc
function mandelbrot(size: i32): i32 {
  let sum: i32 = 0;
  let byteAcc: i32 = 0;
  let bitNum: i32 = 0;

  let y: i32 = 0;
  const sizeF: f64 = toF64(size);

  while (y < size) {
    const ci: f64 = (2.0 * toF64(y) / sizeF) - 1.0;
    let x: i32 = 0;

    while (x < size) {
      let zrzr: f64 = 0.0;
      let zi: f64 = 0.0;
      let zizi: f64 = 0.0;
      const cr: f64 = (2.0 * toF64(x) / sizeF) - 1.5;

      let z: i32 = 0;
      let notDone: bool = true;
      let escape: i32 = 0;

      while (notDone && z < 50) {
        const zr: f64 = zrzr - zizi + cr;
        zi = 2.0 * zr * zi + ci;

        zrzr = zr * zr;
        zizi = zi * zi;

        if (zrzr + zizi > 4.0) {
          notDone = false;
          escape = 1;
        }
        z = z + 1;
      }

      byteAcc = (byteAcc << 1) + escape;
      bitNum = bitNum + 1;

      if (bitNum === 8) {
        sum = sum ^ byteAcc;
        byteAcc = 0;
        bitNum = 0;
      } else if (x === size - 1) {
        byteAcc = byteAcc << (8 - bitNum);
        sum = sum ^ byteAcc;
        byteAcc = 0;
        bitNum = 0;
      }
      x = x + 1;
    }
    y = y + 1;
  }
  return sum;
}

export function main(inner: i32): i32 {
  const size: i32 = inner > 0 ? inner : 500;
  const res: i32 = mandelbrot(size);
  if (size === 500 && res !== 191) {
    return -1;
  }
  if (size === 750 && res !== 50) {
    return -1;
  }
  if (size === 1 && res !== 128) {
    return -1;
  }
  return res;
}
