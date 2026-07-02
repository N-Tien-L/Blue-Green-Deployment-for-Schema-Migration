import http from "k6/http";
import { check, sleep } from "k6";

const BASE_URL =
  __ENV.BASE_URL ||
  "http://127.0.0.1";
const DURATION = __ENV.DURATION || "3m";
const VUS = Number(__ENV.VUS || 50);

export const options = {
  vus: VUS,
  duration: DURATION,
  thresholds: {
    http_req_failed: ["rate<0.01"],
    http_req_duration: ["p(95)<3000"],
  },
};

function productPayload(version) {
  const price = Math.floor(Math.random() * 1000) + 1;
  const name = `demo-${randomSuffix(8)}`;

  if (version === "v2") {
    return {
      name,
      price_amount: price,
      currency: "USD",
    };
  }

  return {
    name,
    price,
  };
}

function randomSuffix(length) {
  const alphabet = "abcdefghijklmnopqrstuvwxyz0123456789";
  let value = "";

  for (let i = 0; i < length; i += 1) {
    value += alphabet[Math.floor(Math.random() * alphabet.length)];
  }

  return value;
}

export default function () {
  const health = http.get(`${BASE_URL}/health`);
  const healthOk = check(health, {
    "health check returns 200": (res) => res.status === 200,
  });

  let version = "v1";
  if (healthOk) {
    const body = health.json();
    version = body.version || version;

    if (__ITER % 20 === 0) {
      console.log(`Current traffic target: ${body.track}/${body.version}`);
    }
  }

  const payload = JSON.stringify(productPayload(version));
  const headers = { "Content-Type": "application/json" };
  const create = http.post(`${BASE_URL}/products`, payload, { headers });

  check(create, {
    "create product returns 200": (res) => res.status === 200,
    "response matches current schema": (res) => {
      if (res.status !== 200) {
        return false;
      }

      const body = res.json();
      return version === "v2"
        ? body.price_amount !== undefined && body.currency !== undefined
        : body.price !== undefined;
    },
  });

  const list = http.get(`${BASE_URL}/products`);
  check(list, {
    "list products returns 200": (res) => res.status === 200,
  });

  sleep(1);
}
