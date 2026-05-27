#!/usr/bin/env ruby
# =============================================================================
# gdrive-down.rb — Download file/folder từ Google Drive bằng rclone
# =============================================================================
#
# YÊU CẦU:
#   - rclone đã cài đặt: https://rclone.org/install/
#   - Đã cấu hình Google Drive remote trong rclone:
#       rclone config  →  chọn Google Drive  →  đặt tên bất kỳ
#     File config mặc định: ~/.config/rclone/rclone.conf
#
# CÚ PHÁP:
#   ./gdrive-down.rb [OPTIONS]
#
# THAM SỐ:
#   -dir  <đường_dẫn>    Thư mục lưu file download (mặc định: thư mục hiện tại)
#   -files <url> [url]   Một hoặc nhiều Google Drive URL hoặc File/Folder ID
#   -h, --help           Hiển thị hướng dẫn này
#
# ĐỊNH DẠNG URL HỖ TRỢ:
#   - File:   https://drive.google.com/file/d/FILE_ID/view
#   - Folder: https://drive.google.com/drive/folders/FOLDER_ID
#   - ID:     FILE_ID hoặc FOLDER_ID (chuỗi 25+ ký tự)
#
# VÍ DỤ:
#   # Download 1 file vào thư mục ./downloads
#   ./gdrive-down.rb -dir ./downloads \
#     -files 'https://drive.google.com/file/d/1GR8eyqoyCdB60fxyJQ3Y-gXkEazrqHlc/view'
#
#   # Download 1 folder vào thư mục hiện tại
#   ./gdrive-down.rb \
#     -files 'https://drive.google.com/drive/folders/1sP9oqqfD4L-kpSFeQe-cI0lY-tj-oGYg'
#
#   # Download nhiều file/folder cùng lúc (tuần tự)
#   ./gdrive-down.rb -dir /tmp/gdrive \
#     -files 'https://drive.google.com/file/d/ID1/view' \
#             'https://drive.google.com/drive/folders/ID2' \
#             'ID3'
#
# GHI CHÚ:
#   - Script tự động refresh OAuth token trước mỗi lần download
#   - Tốc độ tối ưu: --transfers 8, --multi-thread-streams 4, --drive-chunk-size 128M
#   - Nếu file đã tồn tại và không thay đổi, rclone sẽ bỏ qua (không download lại)
# =============================================================================

require 'open3'
require 'fileutils'
require 'json'
require 'io/console'
require_relative 'gdrive-auth'

# ── ANSI colors ───────────────────────────────────────────────────────────────
module C
  RESET  = "\e[0m"
  BOLD   = "\e[1m"
  GREEN  = "\e[32m"
  CYAN   = "\e[36m"
  YELLOW = "\e[33m"
  RED    = "\e[31m"
  BLUE   = "\e[34m"
  GRAY   = "\e[90m"
  def self.green(s)  = "#{GREEN}#{s}#{RESET}"
  def self.cyan(s)   = "#{CYAN}#{s}#{RESET}"
  def self.yellow(s) = "#{YELLOW}#{s}#{RESET}"
  def self.red(s)    = "#{RED}#{s}#{RESET}"
  def self.blue(s)   = "#{BLUE}#{s}#{RESET}"
  def self.gray(s)   = "#{GRAY}#{s}#{RESET}"
  def self.bold(s)   = "#{BOLD}#{s}#{RESET}"
end

# ── Progress bar renderer ─────────────────────────────────────────────────────
class ProgressBar
  BAR_WIDTH = 40

  def initialize(total_bytes = nil)
    @total     = total_bytes
    @rendered  = false
    @start_at  = Time.now
  end

  # Parse rclone --stats-log-level NOTICE output line
  # e.g. "Transferred:   3.993 GiB / 4.180 GiB, 96%, 8.109 MiB/s, ETA 23s"
  def update(line)
    if line =~ /Transferred:\s+([\d.]+\s*\S+)\s*\/\s*([\d.]+\s*\S+),\s*(\d+)%,\s*([\d.]+\s*\S+\/s),\s*ETA\s*(\S+)/
      done_str  = $1
      total_str = $2
      pct       = $3.to_i
      speed     = $4
      eta       = $5
      render(pct, done_str, total_str, speed, eta)
    elsif line =~ /Transferred:\s+([\d.]+\s*\S+)\s*\/\s*([\d.]+\s*\S+),\s*(\d+)%/
      done_str  = $1
      total_str = $2
      pct       = $3.to_i
      render(pct, done_str, total_str, nil, nil)
    end
  end

  def finish(success)
    # Clear progress line and print final status
    print "\r\e[2K"
    if success
      puts C.green("✅ Download complete!")
    else
      puts C.red("❌ Download failed.")
    end
  end

  private

  def render(pct, done, total, speed, eta)
    cols = terminal_width
    bar_w = [cols - 60, 20].max
    bar_w = [bar_w, BAR_WIDTH].min

    filled = (bar_w * pct / 100.0).round
    empty  = bar_w - filled

    bar = C.green("█" * filled) + C.gray("░" * empty)

    pct_str   = C.bold(C.cyan("%3d%%" % pct))
    done_str  = C.yellow(done.strip)
    total_str = C.gray(total.strip)
    speed_str = speed ? C.blue("%-12s" % speed.strip) : " " * 12
    eta_str   = eta   ? C.gray("ETA %-6s" % eta.strip) : ""

    line = "\r #{pct_str} [#{bar}] #{done_str}/#{total_str}  #{speed_str} #{eta_str}"
    print line
    $stdout.flush
    @rendered = true
  end

  def terminal_width
    IO.console&.winsize&.last || 80
  rescue
    80
  end
end

# ── Main downloader ───────────────────────────────────────────────────────────
class GDriveDownloader
  include GDriveAuth

  RCLONE_CONF = GDriveAuth::RCLONE_CONF

  def initialize
    @remote = find_remote
    @token  = nil
  end

  # ── URL parsing ────────────────────────────────────────────────────────────

  def parse_input(input)
    case input
    when /\/folders\/([a-zA-Z0-9_\-]+)/
      { type: :folder, id: $1 }
    when /\/d\/([a-zA-Z0-9_\-]+)/
      { type: :file, id: $1 }
    when /id=([a-zA-Z0-9_\-]+)/
      { type: :file, id: $1 }
    when /\A[a-zA-Z0-9_\-]{25,}\z/
      { type: :unknown, id: input }
    else
      abort C.red("❌ Invalid Google Drive URL or ID: #{input}")
    end
  end

  # ── Drive API ──────────────────────────────────────────────────────────────

  def file_metadata(file_id)
    abort C.red("❌ No OAuth token") unless @token
    out, _, st = Open3.capture3(
      "curl", "-s",
      "-H", "Authorization: Bearer #{@token}",
      "https://www.googleapis.com/drive/v3/files/#{file_id}?fields=id,name,mimeType,size,parents"
    )
    return nil unless st.success?
    data = JSON.parse(out)
    return nil if data["error"]
    data
  rescue
    nil
  end

  # ── Download ───────────────────────────────────────────────────────────────

  def download(input, destination = Dir.pwd)
    refresh_token!

    parsed = parse_input(input)
    id     = parsed[:id]
    type   = parsed[:type]

    if type == :file || type == :unknown
      meta = file_metadata(id)
      if meta
        type = meta["mimeType"] == "application/vnd.google-apps.folder" ? :folder : :file
      end
    end

    FileUtils.mkdir_p(destination)

    puts ""
    puts C.bold("📥 Google Drive Downloader")
    puts C.gray("─" * 60)
    puts "  #{C.gray('ID')}      : #{C.cyan(id)}"
    puts "  #{C.gray('Type')}    : #{C.yellow(type.to_s)}"
    puts "  #{C.gray('Remote')}  : #{C.blue(@remote)}"
    puts "  #{C.gray('Dest')}    : #{File.expand_path(destination)}"
    puts C.gray("─" * 60)
    puts ""

    if type == :folder
      run_with_progress(build_folder_cmd(id, destination), destination)
    else
      download_file(id, destination)
    end
  end

  def download_file(file_id, destination)
    meta = file_metadata(file_id)
    abort C.red("❌ Could not retrieve file metadata for ID: #{file_id}") unless meta&.dig("name")

    filename  = meta["name"]
    parent_id = meta.dig("parents", 0)
    size      = meta["size"].to_i

    puts "  #{C.gray('File')}    : #{C.bold(filename)}"
    puts "  #{C.gray('Size')}    : #{C.yellow(format_size(size))}" if size > 0
    puts ""

    if parent_id
      cmd = build_file_cmd(parent_id, glob_escape(filename), destination)
      run_with_progress(cmd, destination)
    else
      puts C.yellow("⚠️  No parent folder, downloading via API...")
      download_via_api(file_id, filename, destination)
    end
  end

  def build_folder_cmd(folder_id, destination)
    ["rclone", "copy", @remote, destination,
     "--drive-root-folder-id", folder_id,
     "--config", RCLONE_CONF,
     "--transfers", "8",
     "--multi-thread-streams", "4",
     "--drive-chunk-size", "128M",
     "--stats", "0.5s",
     "--stats-log-level", "NOTICE",
     "--log-format", ""]
  end

  def build_file_cmd(parent_id, filename, destination)
    ["rclone", "copy", @remote, destination,
     "--drive-root-folder-id", parent_id,
     "--filter", "+ #{filename}",
     "--filter", "- *",
     "--config", RCLONE_CONF,
     "--transfers", "8",
     "--multi-thread-streams", "4",
     "--drive-chunk-size", "128M",
     "--stats", "0.5s",
     "--stats-log-level", "NOTICE",
     "--log-format", ""]
  end

  # Run rclone and render live progress bar from stderr
  def run_with_progress(cmd, destination)
    bar = ProgressBar.new
    success = false

    Open3.popen3(*cmd) do |_stdin, stdout, stderr, wait_thr|
      # rclone writes stats to stderr
      threads = []
      threads << Thread.new do
        stderr.each_line { |line| bar.update(line) }
      end
      threads << Thread.new do
        stdout.read  # drain stdout
      end
      threads.each(&:join)
      success = wait_thr.value.success?
    end

    bar.finish(success)
    puts C.gray("  → #{File.expand_path(destination)}")
    exit 1 unless success
  end

  def download_via_api(file_id, filename, destination)
    out_path = File.join(destination, filename)
    system("curl", "-L", "-o", out_path,
           "-H", "Authorization: Bearer #{@token}",
           "--progress-bar",
           "https://www.googleapis.com/drive/v3/files/#{file_id}?alt=media")
    if $?.success?
      puts C.green("\n✅ Done → #{out_path}")
    else
      abort C.red("\n❌ Download failed.")
    end
  end

  # ── Utilities ──────────────────────────────────────────────────────────────

  def format_size(bytes)
    return "0 B" if bytes == 0
    units = %w[B KB MB GB TB]
    exp = [(Math.log(bytes) / Math.log(1024)).to_i, units.length - 1].min
    "%.2f %s" % [bytes.to_f / (1024 ** exp), units[exp]]
  end

  def glob_escape(name)
    name.gsub(/[\[\]?*]/) { |c| "\\#{c}" }
  end
end

# ── Entry point ───────────────────────────────────────────────────────────────
def print_usage
  puts "Usage: #{File.basename($0)} -dir <destination> -files <url1> [url2] ..."
  puts ""
  puts "Options:"
  puts "  -dir   <path>   Destination directory (default: current directory)"
  puts "  -files <urls>   One or more Google Drive file/folder URLs or IDs"
  puts ""
  puts "Examples:"
  puts "  #{File.basename($0)} -dir ./downloads -files 'https://drive.google.com/file/d/FILE_ID/view'"
  puts "  #{File.basename($0)} -dir ./downloads -files 'https://drive.google.com/drive/folders/FOLDER_ID'"
  puts "  #{File.basename($0)} -files 'FILE_ID1' 'FILE_ID2' 'FILE_ID3'"
  puts "  #{File.basename($0)} -dir /tmp -files 'https://drive.google.com/file/d/ID1' 'https://drive.google.com/file/d/ID2'"
end

if ARGV.empty? || ARGV.include?("-h") || ARGV.include?("--help")
  print_usage
  exit ARGV.empty? ? 1 : 0
end

# Parse -dir and -files flags
destination = Dir.pwd
files       = []

i = 0
while i < ARGV.length
  case ARGV[i]
  when "-dir"
    destination = ARGV[i + 1] || abort(C.red("❌ -dir requires a path argument"))
    i += 2
  when "-files"
    i += 1
    while i < ARGV.length && !ARGV[i].start_with?("-")
      files << ARGV[i]
      i += 1
    end
  else
    abort C.red("❌ Unknown argument: #{ARGV[i]}") + "\nRun with -h for usage."
  end
end

if files.empty?
  abort C.red("❌ No files specified. Use -files <url1> [url2] ...")
end

begin
  downloader = GDriveDownloader.new
  files.each_with_index do |input, idx|
    puts C.gray("\n[#{idx + 1}/#{files.length}]") if files.length > 1
    downloader.download(input, destination)
  end
rescue Interrupt
  puts "\n#{C.yellow('⚠️  Interrupted.')}"
  exit 1
rescue => e
  abort C.red("❌ Error: #{e.message}")
end
