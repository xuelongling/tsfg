// SPDX-License-Identifier: MIT
// @bench-id: awfy-bounce
// @bench-suite: awfy
// @bench-default-inner: 10
// @bench-fuel: 50000000

class Random {
  seed: i32;

  constructor() {
    this.seed = 74755;
  }

  next(): i32 {
    this.seed = ((this.seed * 1309) + 13849) & 65535;
    return this.seed;
  }
}

class Ball {
  x: i32;
  y: i32;
  xVel: i32;
  yVel: i32;

  constructor(random: Random) {
    this.x = random.next() % 500;
    this.y = random.next() % 500;
    this.xVel = (random.next() % 300) - 150;
    this.yVel = (random.next() % 300) - 150;
  }

  bounce(): bool {
    const xLimit: i32 = 500;
    const yLimit: i32 = 500;
    let bounced: bool = false;

    this.x = this.x + this.xVel;
    this.y = this.y + this.yVel;

    if (this.x > xLimit) {
      this.x = xLimit;
      this.xVel = this.xVel > 0 ? -this.xVel : this.xVel;
      bounced = true;
    }
    if (this.x < 0) {
      this.x = 0;
      this.xVel = this.xVel < 0 ? -this.xVel : this.xVel;
      bounced = true;
    }
    if (this.y > yLimit) {
      this.y = yLimit;
      this.yVel = this.yVel > 0 ? -this.yVel : this.yVel;
      bounced = true;
    }
    if (this.y < 0) {
      this.y = 0;
      this.yVel = this.yVel < 0 ? -this.yVel : this.yVel;
      bounced = true;
    }
    return bounced;
  }
}

function bounceOnce(): i32 {
  const random: Random = new Random();
  const ballCount: i32 = 100;
  let bounces: i32 = 0;
  const balls: Ball[] = [];

  for (let i: i32 = 0; i < ballCount; i++) {
    balls.push(new Ball(random));
  }

  for (let i: i32 = 0; i < 50; i++) {
    for (let j: i32 = 0; j < ballCount; j++) {
      if (balls[j].bounce()) {
        bounces = bounces + 1;
      }
    }
  }
  return bounces;
}

export function main(inner: i32): i32 {
  const iters: i32 = inner > 0 ? inner : 1;
  let total: i32 = 0;
  for (let i: i32 = 0; i < iters; i++) {
    const bounces: i32 = bounceOnce();
    if (bounces !== 1331) {
      return -1;
    }
    total = wrapI32(total + bounces);
  }
  return total;
}
