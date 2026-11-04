# Máy chủ MCP

App có thể làm máy chủ [Model Context Protocol](https://modelcontextprotocol.io) để Claude Desktop, Cursor và các client AI khác đọc database của bạn.

## Bật máy chủ

Vào Preferences, bật **MCP server for AI clients**. Bấm **Copy Client Config** để lấy cấu hình dán vào client.

![Preferences](/screenshots/prefs.webp)

## Bảo mật

- Chỉ lắng nghe trên `127.0.0.1`, máy khác không kết nối được.
- Cần bearer token.
- **Chỉ đọc:** câu lệnh được kiểm tra bằng `safety.isRead`.
- Luật che dữ liệu của kết nối vẫn áp dụng.

::: danger Client đọc được dữ liệu dòng
Khác với khung trợ lý, công cụ `run_query` **trả về dữ liệu dòng** cho client, và client có thể gửi chúng tới nhà cung cấp AI của nó. Client thấy mọi kết nối đã lưu theo tên. Không nên bật tính năng này trên máy có kết nối tới dữ liệu nhạy cảm.
:::

## Các công cụ

| Công cụ | Tác dụng |
|---|---|
| `list_connections` | Các kết nối đã lưu, theo tên và engine |
| `list_tables` | Bảng và view |
| `list_schemas` | Schema hoặc database |
| `list_routines` | Hàm, thủ tục, trigger |
| `describe_table` | Cột, khóa, khóa ngoại, câu lệnh tạo bảng |
| `get_table_ddl` | Câu lệnh tạo bảng |
| `list_indexes` | Index của bảng |
| `list_foreign_keys` | Khóa ngoại theo cả hai chiều |
| `search_schema` | Tìm theo tên bảng |
| `explain_query` | Kế hoạch của câu đọc, không chạy câu đó. Không có trên Oracle vì `EXPLAIN PLAN` ghi vào `PLAN_TABLE` |
| `run_query` | Chạy một câu đọc, trả về tối đa 200 dòng dạng JSON |

Sau khi thêm kết nối, bấm **Restart** để client thấy kết nối mới.
