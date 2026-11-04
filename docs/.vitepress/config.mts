import { defineConfig } from 'vitepress'

export default defineConfig({
  lang: 'vi-VN',
  title: 'mydatabase',
  description: 'Trình quản lý cơ sở dữ liệu native, viết bằng Zig, không webview và không JavaScript.',
  cleanUrls: true,
  lastUpdated: false,
  head: [['link', { rel: 'icon', href: '/logo.png' }]],
  themeConfig: {
    logo: '/logo.png',
    search: {
      provider: 'local',
      options: {
        translations: {
          button: { buttonText: 'Tìm kiếm', buttonAriaLabel: 'Tìm kiếm' },
          modal: {
            noResultsText: 'Không tìm thấy',
            resetButtonTitle: 'Xóa',
            footer: { selectText: 'chọn', navigateText: 'di chuyển', closeText: 'đóng' },
          },
        },
      },
    },
    nav: [
      { text: 'Hướng dẫn', link: '/guide/introduction' },
      { text: 'Tính năng', link: '/guide/tables' },
      { text: 'Tham khảo', link: '/reference/shortcuts' },
    ],
    sidebar: [
      {
        text: 'Bắt đầu',
        items: [
          { text: 'Giới thiệu', link: '/guide/introduction' },
          { text: 'Cài đặt và build', link: '/guide/install' },
          { text: 'Dùng thử trong 5 phút', link: '/guide/quick-start' },
        ],
      },
      {
        text: 'Kết nối',
        items: [
          { text: 'Tạo và quản lý kết nối', link: '/guide/connections' },
          { text: 'SSH, SOCKS và tunnel', link: '/guide/tunnels' },
          { text: 'An toàn: Safe Mode và Masking', link: '/guide/safety' },
        ],
      },
      {
        text: 'Làm việc với dữ liệu',
        items: [
          { text: 'Xem và sửa bảng', link: '/guide/tables' },
          { text: 'Viết và chạy SQL', link: '/guide/queries' },
          { text: 'Nhập, xuất, chép, backup', link: '/guide/data' },
        ],
      },
      {
        text: 'Công cụ',
        items: [
          { text: 'Cấu trúc và công cụ', link: '/guide/tools' },
          { text: 'Trợ lý AI', link: '/guide/ai' },
          { text: 'Máy chủ MCP', link: '/guide/mcp' },
        ],
      },
      {
        text: 'Tham khảo',
        items: [
          { text: 'Phím tắt', link: '/reference/shortcuts' },
          { text: 'Dòng lệnh và liên kết', link: '/reference/cli' },
          { text: 'Các engine', link: '/reference/engines' },
          { text: 'Đã kiểm tra đến đâu', link: '/reference/status' },
          { text: 'Kiến trúc cho lập trình viên', link: '/reference/architecture' },
        ],
      },
    ],
    outline: { label: 'Trên trang này' },
    docFooter: { prev: 'Trang trước', next: 'Trang sau' },
    darkModeSwitchLabel: 'Giao diện',
    sidebarMenuLabel: 'Mục lục',
    returnToTopLabel: 'Lên đầu trang',
  },
})
