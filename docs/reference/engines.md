# Các engine

| Engine | Cách kết nối | Lưới sửa được | Ghi chú |
|---|---|---|---|
| **SQLite** | Thư viện hệ thống | Có | Không có regex |
| **PostgreSQL** | Giao thức v3 tự viết; SCRAM-SHA-256, MD5, cleartext | Có | Sửa qua `ctid` hoặc khóa chính |
| **MySQL / MariaDB** | Tự viết; `mysql_native_password`, `caching_sha2_password` | Có | Hủy câu lệnh bằng `KILL QUERY` |
| **SQL Server** | TDS 7.4 tự viết, đăng nhập SQL Server | Có | Không có đăng nhập Windows, không có regex |
| **Oracle** | OCI từ Instant Client | Có, qua `ROWID` hoặc khóa chính | Service name hoặc `sid:NAME` |
| **ClickHouse** | Giao diện HTTP | Chỉ đọc | Sửa cấu trúc chưa viết theo cú pháp của ClickHouse |
| **DuckDB** | C API, nạp lúc chạy | Có | Mỗi file chỉ một kết nối |
| **Redis** | RESP2 | Duyệt khóa | Lệnh gõ trong trình soạn |
| **SeaweedFS** | Filer HTTP (cổng 8888) | Duyệt thư mục | Lệnh `ls`, `cat`, `upload`... gõ trong trình soạn |
| **MongoDB** | OP_MSG, SCRAM-SHA-256 | Dạng query | Viết kiểu mongosh |
| **Cassandra** | CQL native v4 | Dạng query | Mở `SELECT ... LIMIT` vì CQL không phân trang theo offset |

## Chi tiết theo engine

### Oracle

- Đăng nhập **một lần** mỗi khi mở, vì đăng nhập sai có thể khóa tài khoản.
- Phân trang bằng `ROWNUM` với bản cũ hơn 12c, chọn theo phiên bản máy chủ.
- Ô dừng ở 256 KB với CLOB, LONG; 4 KB với BLOB. Không hiện object và BFILE.
- `EXPLAIN PLAN` không chạy được trên standby, vì không ghi được `PLAN_TABLE`.

### SQL Server

- Lệnh `BEGIN` trần được đổi thành `BEGIN TRANSACTION`.
- TLS được chuyển trong gói PRELOGIN.

### MySQL

- Dashboard không cho biết ai chặn ai.
- Sửa cột tính toán phải dùng SQL.

## Chưa hỗ trợ

TablePro có 37 đến 47 engine (các trang của nó ghi khác nhau). Ở đây có 10 engine, tính cả MariaDB là 11. Xem danh sách đầy đủ những gì chưa có ở [Đã kiểm tra đến đâu](/reference/status#chua-co).
