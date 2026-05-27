# Google Drive Scripts

Bộ script Ruby để tương tác với Google Drive qua rclone.

## Yêu cầu

- [rclone](https://rclone.org/install/) đã cài đặt
- Đã cấu hình Google Drive remote:
  ```bash
  rclone config
  # → New remote → Google Drive → đặt tên bất kỳ → follow OAuth
  ```

---

## gdrive-list.rb — List files & folders trong thư mục

```bash
./gdrive-list.rb <folder_url_or_id>
```

**Ví dụ:**
```bash
./gdrive-list.rb 'https://drive.google.com/drive/folders/1sP9oqqfD4L-kpSFeQe-cI0lY-tj-oGYg'
./gdrive-list.rb '1sP9oqqfD4L-kpSFeQe-cI0lY-tj-oGYg'
```

**Output:**
- In danh sách file & thư mục con trực tiếp (tên, size, link) ra terminal
- Tạo file `<tên_thư_mục>.md` với bảng markdown cực kỳ trực quan

---

## gdrive-down.rb — Download file/folder

```bash
./gdrive-down.rb -dir <thư_mục_lưu> -files <url1> [url2] ...
```

| Tham số | Mô tả |
|---------|-------|
| `-dir`  | Thư mục lưu file (mặc định: thư mục hiện tại) |
| `-files` | Một hoặc nhiều Google Drive URL hoặc ID |

**Ví dụ:**
```bash
# Download 1 file
./gdrive-down.rb -dir ./downloads \
  -files 'https://drive.google.com/file/d/FILE_ID/view'

# Download 1 folder
./gdrive-down.rb -dir ./downloads \
  -files 'https://drive.google.com/drive/folders/FOLDER_ID'

# Download nhiều file cùng lúc
./gdrive-down.rb -dir ./downloads \
  -files 'https://drive.google.com/file/d/ID1' \
          'https://drive.google.com/file/d/ID2' \
          'FOLDER_ID'
```

---

## gdrive-up.rb — Upload file lên Drive

```bash
./gdrive-up.rb -to <folder_url_or_id> -files <file1> [file2] ...
```

| Tham số | Mô tả |
|---------|-------|
| `-to`   | Google Drive folder URL hoặc Folder ID đích |
| `-files` | Một hoặc nhiều file/thư mục local cần upload |

**Ví dụ:**
```bash
# Upload 1 file
./gdrive-up.rb -to 'https://drive.google.com/drive/folders/FOLDER_ID' \
  -files ./video.mp4

# Upload nhiều file
./gdrive-up.rb -to 'FOLDER_ID' \
  -files ./file1.mp3 ./file2.mp4

# Upload cả thư mục
./gdrive-up.rb -to 'FOLDER_ID' -files ./my-folder/
```

---

## Ghi chú

- Token OAuth tự động refresh trước mỗi thao tác
- Tốc độ tối ưu: 8 transfers, chunk size 128MB
- File đã tồn tại và không thay đổi sẽ được bỏ qua (không upload/download lại)
- Shared auth logic nằm trong `gdrive-auth.rb` (không chạy trực tiếp)
