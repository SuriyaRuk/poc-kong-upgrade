# Kong Upgrade PoC — Results

_Generated: 2026-06-23T17:35:00Z_

> completed

| Step | Image | kong version | Migrations | Entities survived | Traffic | Result |
|------|-------|--------------|-----------|-------------------|---------|--------|
| 3.4.2 | `kong:3.4.2` | 3.4.2 | bootstrap OK | svc=1 route=1 cons=1 | 200(key)=200 401(no-key)=401 | PASS |
| 3.5.0 | `kong:3.5.0` | 3.5.0 | up+finish OK | svc=1 route=1 cons=1 | 200(key)=200 401(no-key)=401 | PASS |
| 3.6.1 | `kong:3.6.1` | 3.6.1 | up+finish OK | svc=1 route=1 cons=1 | 200(key)=200 401(no-key)=401 | PASS |
| 3.7.1 | `kong:3.7.1` | 3.7.1 | up+finish OK | svc=1 route=1 cons=1 | 200(key)=200 401(no-key)=401 | PASS |
| 3.8.0 | `kong:3.8.0` | 3.8.0 | up+finish OK | svc=1 route=1 cons=1 | 200(key)=200 401(no-key)=401 | PASS |
| 3.9.2-patch | `suriyaruk/kong-oss-3.9.2-patch:3.9.2-1.31.1.1-rpm` | 3.9.2 | up+finish OK | svc=1 route=1 cons=1 | 200(key)=200 401(no-key)=401 | PASS |
