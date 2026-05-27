#!/usr/bin/env ruby
# =============================================================================
# gdrive-up.rb — Upload file lên Google Drive bằng rclone
# =============================================================================
#
# YÊU CẦU:
#   - rclone đã cài đặt: https://rclone.org/install/
#   - Đã cấu hình Google Drive remote trong rclone:
#       rclone config  →  chọn Google Drive  →  đặt tên bất kỳ
#     File config mặc định: ~/.config/rclone/rclone.conf
#
# CÚ PHÁP:
#   ./gdrive-up.rb -to <folder_url_or_id> -files <file1> [file2] ...
#
# THAM SỐ:
#   -to    <url|id>      Google Drive folder URL hoặc Folder ID đích
#   -files <paths>       Một hoặc nhiều file/thư mục local cần upload
#   -h, --help           Hiển thị hướng dẫn này
#
# ĐỊNH DẠNG URL HỖ TRỢ:
#   - Folder: https://drive.google.com/drive/folders/FOLDER_ID
#   - ID:     FOLDER_ID (chuỗi 25+ ký tự)
#
# VÍ DỤ:
#   # Upload 1 file
#   ./gdrive-up.rb -to 'https://drive.google.com/drive/folders/FOLDER_ID' \
#     -files ./video.mp4
#
#   # Upload nhiều file
#   ./gdrive-up.rb -to 'FOLDER_ID' \
#     -files ./file1.mp3 ./file2.mp4 ./folder/
#
# GHI CHÚ:
#   - Script tự động refresh OAuth token trước khi upload
#   - Tốc độ tối ưu: --transfers 8, --drive-chunk-size 128M
#   - Nếu file đã tồn tại và không thay đổi, rclone sẽ bỏ qua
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
  def self.green(s);  "#{GREEN}#{s}#{RESET}";  end
  def self.cyan(s);   "#{CYAN}#{s}#{RESET}";   end
  def self.yellow(s); "#{YELLOW}#{s}#{RESET}"; end
  def self.red(s);    "#{RED}#{s}#{RESET}";    end
  def self.blue(s);   "#{BLUE}#{s}#{RESET}";   end
  def self.gray(s);   "#{GRAY}#{s}#{RESET}";   end
  def self.bold(s);   "#{BOLD}#{s}#{RESET}";   end
end

# ── Progress bar renderer ─────────────────────────────────────────────────────
class ProgressBar
  BAR_WIDTH = 40

  def update(line)
    if line =~ /Transferred:\s+([\d.]+\s*\S+)\s*\/\s*([\d.]+\s*\S+),\s*(\d+)%,\s*([\d.]+\s*\S+\/s),\s*ETA\s*(\S+)/
      render($3.to_i, $1, $2, $4, $5)
    elsif line =~ /Transferred:\s+([\d.]+\s*\S+)\s*\/\s*([\d.]+\s*\S+),\s*(\d+)%/
      render($3.to_i, $1, $2, nil, nil)
    end
  end

  def finish(success)
    print "\r\e[2K"
    if success
      puts C.green("✅ Upload complete!")
    else
      puts C.red("❌ Upload failed.")
    end
  end

  private

  def render(pct, done, total, speed, eta)
    cols  = (IO.console&.winsize&.last rescue 80) || 80
    bar_w = [[cols - 60, 20].max, BAR_WIDTH].min
    filled = (bar_w * pct / 100.0).round
    empty  = bar_w - filled

    bar       = C.green("█" * filled) + C.gray("░" * empty)
    pct_str   = C.bold(C.cyan("%3d%%" % pct))
    done_str  = C.yellow(done.strip)
    total_str = C.gray(total.strip)
    speed_str = speed ? C.blue("%-12s" % speed.strip) : " " * 12
    eta_str   = eta   ? C.gray("ETA %-6s" % eta.strip) : ""

    print "\r #{pct_str} [#{bar}] #{done_str}/#{total_str}  #{speed_str} #{eta_str}"
    $stdout.flush
  end
end

# ── GDriveUploader ────────────────────────────────────────────────────────────
class GDriveUploader
  include GDriveAuth

  RCLONE_CONF = GDriveAuth::RCLONE_CONF

  def initialize
    @remote = find_remote
    @token  = nil
  end

  # ── URL parsing ────────────────────────────────────────────────────────────

  def extract_folder_id(input)
    case input
    when /\/folders\/([a-zA-Z0-9_\-]+)/
      $1
    when /\A[a-zA-Z0-9_\-]{25,}\z/
      input
    else
      abort C.red("❌ Invalid Google Drive folder URL or ID: #{input}")
    end
  end

  # ── Upload ─────────────────────────────────────────────────────────────────

  def upload(destination_url, local_paths)
    refresh_token!

    folder_id = extract_folder_id(destination_url)
    folder_url = "https://drive.google.com/drive/folders/#{folder_id}"

    # Validate local paths
    local_paths.each do |path|
      abort C.red("❌ File not found: #{path}") unless File.exist?(path)
    end

    puts ""
    puts C.bold("📤 Google Drive Uploader")
    puts C.gray("─" * 60)
    puts "  #{C.gray('Destination')} : #{C.cyan(folder_url)}"
    puts "  #{C.gray('Remote')}      : #{C.blue(@remote)}"
    puts "  #{C.gray('Files')}       : #{local_paths.length} item(s)"
    local_paths.each { |p| puts "    #{C.gray('•')} #{p}" }
    puts C.gray("─" * 60)
    puts ""

    local_paths.each_with_index do |path, idx|
      puts C.gray("[#{idx + 1}/#{local_paths.length}]") if local_paths.length > 1
      upload_one(path, folder_id)
    end
  end

  def upload_one(local_path, folder_id)
    name = File.basename(local_path)
    size = File.directory?(local_path) ? nil : File.size(local_path)

    puts "  #{C.gray('File')}   : #{C.bold(name)}"
    puts "  #{C.gray('Size')}   : #{C.yellow(format_size(size))}" if size
    puts ""

    if File.directory?(local_path)
      # Upload entire directory
      cmd = ["rclone", "copy", local_path, @remote,
             "--drive-root-folder-id", folder_id,
             "--config", RCLONE_CONF,
             "--transfers", "8",
             "--drive-chunk-size", "128M",
             "--stats", "0.5s",
             "--stats-log-level", "NOTICE",
             "--log-format", ""]
    else
      # Upload single file: use copyto to place it directly in the folder
      cmd = ["rclone", "copyto", local_path, "#{@remote}:#{name}",
             "--drive-root-folder-id", folder_id,
             "--config", RCLONE_CONF,
             "--transfers", "8",
             "--multi-thread-streams", "4",
             "--drive-chunk-size", "128M",
             "--stats", "0.5s",
             "--stats-log-level", "NOTICE",
             "--log-format", ""]
    end

    run_with_progress(cmd)
    puts C.gray("  → #{@remote} / folder:#{folder_id} / #{name}")
    puts ""
  end

  def run_with_progress(cmd)
    bar = ProgressBar.new
    success = false

    Open3.popen3(*cmd) do |_stdin, stdout, stderr, wait_thr|
      threads = []
      threads << Thread.new { stderr.each_line { |line| bar.update(line) } }
      threads << Thread.new { stdout.read }
      threads.each(&:join)
      success = wait_thr.value.success?
    end

    bar.finish(success)
    exit 1 unless success
  end

  # ── Utilities ──────────────────────────────────────────────────────────────

  def format_size(bytes)
    return "—" if bytes.nil? || bytes == 0
    units = %w[B KB MB GB TB]
    exp = [(Math.log(bytes) / Math.log(1024)).to_i, units.length - 1].min
    "%.2f %s" % [bytes.to_f / (1024 ** exp), units[exp]]
  end
end

# ── Entry point ───────────────────────────────────────────────────────────────
def print_usage
  puts "Usage: #{File.basename($0)} -to <folder_url_or_id> -files <file1> [file2] ..."
  puts ""
  puts "Options:"
  puts "  -to    <url|id>   Google Drive destination folder URL or ID"
  puts "  -files <paths>    One or more local files or directories to upload"
  puts "  -h, --help        Show this help"
  puts ""
  puts "Examples:"
  puts "  #{File.basename($0)} -to 'https://drive.google.com/drive/folders/FOLDER_ID' -files ./video.mp4"
  puts "  #{File.basename($0)} -to 'FOLDER_ID' -files ./file1.mp3 ./file2.mp4 ./mydir/"
end

if ARGV.empty? || ARGV.include?("-h") || ARGV.include?("--help")
  print_usage
  exit ARGV.empty? ? 1 : 0
end

# Parse arguments
destination = nil
files       = []

i = 0
while i < ARGV.length
  case ARGV[i]
  when "-to"
    destination = ARGV[i + 1] || abort(C.red("❌ -to requires a folder URL or ID"))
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

abort C.red("❌ Missing -to argument. Specify a Google Drive folder URL or ID.") unless destination
abort C.red("❌ No files specified. Use -files <file1> [file2] ...") if files.empty?

begin
  GDriveUploader.new.upload(destination, files)
rescue Interrupt
  puts "\n#{C.yellow('⚠️  Interrupted.')}"
  exit 1
rescue => e
  abort C.red("❌ Error: #{e.message}")
end
