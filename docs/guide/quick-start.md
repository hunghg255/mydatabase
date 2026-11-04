# Dùng thử trong 5 phút

Bạn không cần máy chủ nào để thử: app có sẵn một database SQLite mẫu về cửa hàng, với khách hàng, sản phẩm và đơn hàng.

## 1. Mở database mẫu

Trên màn hình đầu, bấm **Open Sample Database**.

![Màn hình đầu](/screenshots/welcome.webp)

## 2. Xem một bảng

Bấm `orders` ở thanh bên. Bảng mở trong một tab với 50 dòng đầu.

![Bảng orders](/screenshots/table.webp)

Thử vài thao tác:

- Bấm tiêu đề cột để sắp xếp.
- Nhấn chuột phải vào một ô để xem các lệnh của ô đó.
- Nhấn `Ctrl+I` để xem toàn bộ một dòng.
- Bấm đúp vào ô để sửa. Thay đổi chỉ được ghi khi bạn bấm **Save**.

## 3. Viết một câu SQL

Bấm **New Query** rồi dán câu sau, nhấn `Ctrl+Enter` để chạy:

```sql
SELECT c.city,
  COUNT(DISTINCT o.id) AS orders,
  ROUND(SUM(i.quantity * p.price), 2) AS revenue
FROM orders o
JOIN customers c ON c.id = o.customer_id
JOIN order_items i ON i.order_id = o.id
JOIN products p ON p.id = i.product_id
GROUP BY c.city
ORDER BY revenue DESC;
```

![Kết quả truy vấn](/screenshots/query.webp)

## 4. Xem sơ đồ quan hệ

Bấm **ER Diagram** trên thanh công cụ. Có thể kéo các thẻ bảng, và xuất ra SVG.

![Sơ đồ ER](/screenshots/er.webp)

## 5. Mở một file dữ liệu

Bấm **Open Data File…** trên màn hình đầu và chọn file CSV, JSON hoặc Excel. App đưa dữ liệu vào một database tạm trong bộ nhớ để bạn truy vấn bằng SQL, và không đụng vào file gốc.

## Tiếp theo

- [Tạo kết nối tới máy chủ của bạn](/guide/connections)
- [Đặt Safe Mode trước khi làm việc với dữ liệu thật](/guide/safety)
