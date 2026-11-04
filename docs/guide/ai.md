# Trợ lý AI

Khung chat ở bên phải, mở bằng nút **Assistant** hoặc `Ctrl+Alt+A`. Có thể hỏi về database, nhờ viết hoặc giải thích SQL. Khối SQL trong câu trả lời mở được vào tab query.

![Khung trợ lý](/screenshots/assistant.webp)

## Nhà cung cấp

| Nhà cung cấp | Cần gì |
|---|---|
| Anthropic (Claude) | Khóa API |
| OpenAI | Khóa API |
| Ollama | Ollama chạy trên máy (`http://localhost:11434`), không cần khóa |
| Custom | Địa chỉ của máy chủ tương thích OpenAI, khóa nếu có |

Khóa API nằm trong kho bảo mật của hệ điều hành. Model và địa chỉ đổi trong phần cài đặt của khung chat.

## Những gì được gửi đi

| Có gửi | Không gửi |
|---|---|
| Tên các bảng và view | **Dòng dữ liệu** |
| Tên và kiểu cột của các bảng được nhắc tới | Nội dung `DBMS_OUTPUT` và thông báo máy chủ |
| Tên của kết nối và loại engine | Mật khẩu |
| Câu SQL bạn hỏi | |

App hỏi ý kiến **một lần cho mỗi phiên và mỗi nhà cung cấp** trước khi gửi. Máy chủ chạy trên chính máy bạn thì không cần hỏi, vì dữ liệu không rời máy.

::: tip Dữ liệu nhạy cảm
Nếu không muốn cả tên bảng rời khỏi máy, hãy dùng **Ollama**. Lưu ý: bản thân câu SQL bạn dán vào có thể chứa giá trị thật.
:::

## Lệnh `/`

| Lệnh | Tác dụng |
|---|---|
| `/explain SQL` | Giải thích câu lệnh |
| `/optimize SQL` | Cách làm câu lệnh nhanh hơn |
| `/review SQL` | Tìm rủi ro và sai sót |
| `/fix SQL` | Sửa câu lệnh lỗi |
| `/clear` | Bắt đầu lại cuộc trò chuyện |
| `/help` | Danh sách lệnh |

## Nhắc tới bảng bằng `@`

Gõ `@` rồi vài chữ, app gợi ý tên bảng ngay dưới ô nhập. Bấm để chèn. Bảng được nhắc tới sẽ gửi kèm danh sách cột, giúp câu trả lời chính xác hơn.

## Trong trình soạn SQL

Menu **Ask AI** trên thanh công cụ của tab query có Explain, Optimize và Review cho câu tại con trỏ. Khi câu lệnh lỗi, nút **Fix with AI** gửi lỗi đó cho trợ lý.
