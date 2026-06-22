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
    // Để thấy sự khác biệt, ta có thể cho phép rớt 0%, nếu rớt là fail test
    http_req_failed: ["rate<0.01"],
    http_req_duration: ["p(95)<2000"], // Cho phép duration dài hơn vì có retry sleep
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
    "kiểm tra health trả về 200": (res) => res.status === 200,
  });

  let version = "v1";
  if (healthOk) {
    const body = health.json();
    version = body.version || version;

    if (__ITER % 20 === 0) {
      console.log(`mục tiêu traffic hiện tại: ${body.track}/${body.version}`);
    }
  }

  const payload = JSON.stringify(productPayload(version));
  const headers = { "Content-Type": "application/json" };

  // --- BẮT ĐẦU CƠ CHẾ RETRY ---
  let create;
  let maxRetries = 5; // Cho phép thử lại 5 lần (~5 giây nếu hệ thống bận)

  for (let i = 0; i < maxRetries; i++) {
    // Đặt timeout 2 giây để tránh bị treo 60s khi Database bị khóa và ngắt kết nối
    create = http.post(`${BASE_URL}/products`, payload, { headers, timeout: '2s' });

    // Nếu thành công thì thoát vòng lặp ngay
    if (create.status === 200 || create.status === 201) {
      break;
    }

    // Khóa Read-Only hoặc đứt kết nối sẽ gây ra 500, 503 hoặc 0 (timeout)
    if (create.status >= 500 || create.status === 0) {
      console.log(`[VUS ${__VU}] Request bị chặn (Mã lỗi ${create.status}). Đang thử lại ${i + 1}/${maxRetries}...`);
      sleep(1); // Chờ hệ thống Switch sang Green rồi thử lại
    } else {
      // Các lỗi khác (ví dụ sai định dạng JSON - 400) thì không cần retry
      break;
    }
  }
  // --- KẾT THÚC CƠ CHẾ RETRY ---

  check(create, {
    "tạo sản phẩm trả về 200": (res) => res.status === 200,
    "phản hồi khớp với schema hiện tại": (res) => {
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
    "lấy danh sách sản phẩm trả về 200": (res) => res.status === 200,
  });

  sleep(1);
}
