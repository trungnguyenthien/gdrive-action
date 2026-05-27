#!/usr/bin/env ruby
# =============================================================================
# gdrive-list.rb — List files trong một thư mục Google Drive
# =============================================================================
#
# YÊU CẦU:
#   - rclone đã cài đặt và cấu hình Google Drive remote
#   - File config: ~/.config/rclone/rclone.conf
#
# CÚ PHÁP:
#   ./gdrive-list.rb <google_drive_folder_url_or_id>
#
# VÍ DỤ:
#   ./gdrive-list.rb 'https://drive.google.com/drive/folders/1sP9oqqfD4L-kpSFeQe-cI0lY-tj-oGYg'
#   ./gdrive-list.rb '1sP9oqqfD4L-kpSFeQe-cI0lY-tj-oGYg'
#
# OUTPUT:
#   - In danh sách file ra terminal
#   - Lưu kết quả vào file <tên_thư_mục>.md
# =============================================================================

require 'open3'
require 'json'
require 'time'
require 'uri'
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

# ── GDriveLister ──────────────────────────────────────────────────────────────
class GDriveLister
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

  # ── Drive API ──────────────────────────────────────────────────────────────

  def folder_metadata(folder_id)
    api_get("files/#{folder_id}?fields=id,name,mimeType")
  end

  def list_files(folder_id, page_token: nil)
    q = URI.encode_www_form_component("'#{folder_id}' in parents and trashed=false")
    fields = URI.encode_www_form_component("files(id,name,mimeType,size,modifiedTime,webViewLink),nextPageToken")
    url = "https://www.googleapis.com/drive/v3/files?q=#{q}&fields=#{fields}&pageSize=1000&orderBy=name"
    url += "&pageToken=#{page_token}" if page_token
    api_get(url, raw_url: true)
  end

  def api_get(path, raw_url: false)
    abort C.red("❌ No OAuth token") unless @token
    url = raw_url ? path : "https://www.googleapis.com/drive/v3/#{path}"
    
    3.times do |attempt|
      begin
        out, _, st = Open3.capture3(
          "curl", "-s",
          "-H", "Authorization: Bearer #{@token}",
          url
        )
        if st.success?
          data = JSON.parse(out)
          if data["error"]
            if attempt < 2
              sleep 1.5
              next
            end
            return nil
          end
          return data
        end
      rescue
        sleep 1.5 if attempt < 2
      end
    end
    nil
  end

  # ── Format helpers ─────────────────────────────────────────────────────────

  def format_size(bytes)
    bytes_i = bytes.to_i
    return "—" if bytes_i <= 0
    units = %w[B KB MB GB TB]
    exp = [(Math.log(bytes_i) / Math.log(1024)).to_i, units.length - 1].min
    "%.2f %s" % [bytes_i.to_f / (1024 ** exp), units[exp]]
  end

  def is_folder?(mime)
    mime == "application/vnd.google-apps.folder"
  end

  # ── Main list ──────────────────────────────────────────────────────────────

  def list(input)
    refresh_token!

    folder_id = extract_folder_id(input)

    # Get folder name
    print C.gray("📂 Fetching folder info... ")
    meta = meta = folder_metadata(folder_id)
    abort C.red("\n❌ Could not access folder: #{folder_id}") unless meta
    folder_name = meta["name"]
    puts C.bold(C.cyan(folder_name))

    # Fetch all files (direct children only)
    print C.gray("📋 Listing files... ")
    all_files = []
    page_token = nil
    loop do
      result = list_files(folder_id, page_token: page_token)
      abort C.red("\n❌ Could not list files") unless result
      all_files.concat(result["files"] || [])
      page_token = result["nextPageToken"]
      break unless page_token
    end
    puts C.green("#{all_files.length} items found")
    puts ""

    # Separate folders and files
    folders = all_files.select { |f| is_folder?(f["mimeType"]) }.sort_by { |f| f["name"] }
    files   = all_files.reject { |f| is_folder?(f["mimeType"]) }.sort_by { |f| f["name"] }

    # Print to terminal
    print_table(folder_name, folders, files)

    # Write markdown output
    md_file = "#{sanitize_filename(folder_name)}.md"
    write_markdown(md_file, folder_name, folder_id, folders, files)

    puts ""
    puts C.green("✅ Saved to: #{md_file}")
  end

  def print_table(folder_name, folders, files)
    puts C.bold("📁 #{folder_name}")
    puts C.gray("─" * 80)

    unless folders.empty?
      puts C.yellow("  Folders (#{folders.length}):")
      folders.each do |f|
        puts "    #{C.blue('📁')} #{C.bold(f['name'])}"
        puts "       #{C.gray('Link:')} #{f['webViewLink']}"
      end
      puts ""
    end

    unless files.empty?
      puts C.cyan("  Files (#{files.length}):")
      files.each_with_index do |f, i|
        size_str = format_size(f["size"])
        puts "    #{C.gray('%3d.' % (i+1))} #{C.bold(f['name'])}"
        puts "         #{C.gray('Size:')} #{C.yellow(size_str.ljust(12))}  #{C.gray('Link:')} #{f['webViewLink']}"
      end
    end

    puts C.gray("─" * 80)
    total_size = files.sum { |f| f["size"].to_i }
    puts "  #{C.gray('Total:')} #{C.yellow(format_size(total_size))}  (#{files.length} files, #{folders.length} folders)"
  end

  def write_markdown(md_file, folder_name, folder_id, folders, files)
    folder_url = "https://drive.google.com/drive/folders/#{folder_id}"
    total_size = files.sum { |f| f["size"].to_i }
    now = Time.now.strftime("%Y-%m-%d %H:%M:%S")

    lines = []
    lines << "# 📁 #{folder_name}"
    lines << ""
    lines << "> **Google Drive Folder:** [#{folder_name}](#{folder_url})"
    lines << "> **Listed at:** #{now}"
    lines << "> **Total:** #{files.length} files, #{folders.length} folders — #{format_size(total_size)}"
    lines << ""

    unless folders.empty?
      lines << "## 📂 Thư mục con (#{folders.length})"
      lines << ""
      lines << "| # | Tên thư mục | Link |"
      lines << "|---|-------------|------|"
      folders.each_with_index do |f, i|
        name = f["name"].gsub("|", "\\|")
        link = f["webViewLink"] || "https://drive.google.com/drive/folders/#{f['id']}"
        lines << "| #{i+1} | #{name} | [🔗 Mở](#{link}) |"
      end
      lines << ""
    end

    unless files.empty?
      lines << "## 📄 Files (#{files.length})"
      lines << ""
      lines << "| # | Tên file | Size | Link |"
      lines << "|---|----------|------|------|"
      files.each_with_index do |f, i|
        name = f["name"].gsub("|", "\\|")
        size = format_size(f["size"])
        link = f["webViewLink"] || "https://drive.google.com/file/d/#{f['id']}/view"
        lines << "| #{i+1} | #{name} | #{size} | [⬇️ Download](#{link}) |"
      end
      lines << ""
    end

    lines << "---"
    lines << "*Generated by gdrive-list.rb*"

    File.write(md_file, lines.join("\n") + "\n")
  end

  def sanitize_filename(name)
    name.gsub(/[\/\\:*?"<>|]/, "_").strip
  end
end

# ── Entry point ───────────────────────────────────────────────────────────────
if ARGV.empty? || ARGV.include?("-h") || ARGV.include?("--help")
  puts "Usage: #{File.basename($0)} <google_drive_folder_url_or_id>"
  puts ""
  puts "Examples:"
  puts "  #{File.basename($0)} 'https://drive.google.com/drive/folders/FOLDER_ID'"
  puts "  #{File.basename($0)} 'FOLDER_ID'"
  exit ARGV.empty? ? 1 : 0
end

begin
  GDriveLister.new.list(ARGV[0])
rescue Interrupt
  puts "\n#{C.yellow('⚠️  Interrupted.')}"
  exit 1
rescue => e
  abort C.red("❌ Error: #{e.message}\n#{e.backtrace.first}")
end
