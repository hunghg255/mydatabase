# Dòng lệnh và liên kết

## Dòng lệnh

```sh
mydatabase.exe                     # mở app, xem "Mở lại phiên làm việc"
mydatabase.exe du-lieu.csv         # mở file dữ liệu trong database tạm
mydatabase.exe cua-hang.sqlite     # mở file database
mydatabase.exe --connect "Tên"     # mở kết nối đã lưu theo tên
mydatabase.exe --help              # in hướng dẫn rồi thoát
mydatabase.exe --version           # in phiên bản rồi thoát
```

`--help` và `--version` thoát trước khi tạo cửa sổ hay đọc danh sách kết nối. Với tùy chọn hoặc liên kết app không hiểu, app báo lỗi, thoát với mã 2 và không mở gì.

| Đuôi file | Cách mở |
|---|---|
| `.db`, `.sqlite`, `.sqlite3`, `.db3` | Database SQLite. Được lưu thành một kết nối nếu chưa có |
| `.duckdb`, `.ddb` | Database DuckDB. Được lưu thành một kết nối nếu chưa có |
| `.csv`, `.tsv`, `.txt`, `.json`, `.jsonl`, `.ndjson`, `.xlsx` | Dữ liệu trong database SQLite tạm |

## Liên kết `mydatabase://`

```text
mydatabase://connect/Tên%20kết%20nối
```

Trên Windows, bấm **Preferences → Open mydatabase:// Links Here** để đăng ký. Nút này ghi vào `HKCU\Software\Classes\mydatabase`, chỉ áp dụng cho người dùng hiện tại.

::: tip Liên kết không chạy được câu lệnh
Liên kết chỉ mở được kết nối đã lưu theo tên. App từ chối mọi đường dẫn khác, và không có cách nào truyền SQL qua liên kết.
:::

Mở kết nối vẫn tạo một lần đăng nhập vào máy chủ.

## Chạy không hiện cửa sổ

Dành cho kiểm thử giao diện, không mở cửa sổ thật:

```sh
mydatabase.exe --myzig-snapshot=shot.png --myzig-script="click:Open Sample Database;click:customers"
```

Mọi ảnh trong tài liệu này đều được chụp bằng cách trên.
