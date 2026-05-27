# =============================================================================
# gdrive-auth.rb — Shared Google Drive authentication helper
# =============================================================================
# Dùng chung cho gdrive-down.rb và gdrive-list.rb
# Không chạy trực tiếp file này.
# =============================================================================

require 'open3'
require 'json'

module GDriveAuth
  RCLONE_CONF = File.expand_path("~/.config/rclone/rclone.conf")

  # Tìm remote Google Drive đầu tiên trong rclone config
  def find_remote
    stdout, _, _ = Open3.capture3("rclone", "listremotes", "--config", RCLONE_CONF)
    remotes = stdout.lines.map(&:strip).reject(&:empty?)
    remote = remotes.find { |r| r =~ /^gdrive/i || r =~ /^drive/i } || remotes.first
    abort C.red("❌ No Google Drive remote configured. Run: rclone config") unless remote
    remote
  end

  # Refresh OAuth token (force rclone to renew nếu hết hạn)
  def refresh_token!
    print C.gray("🔑 Refreshing token... ")
    Open3.capture3("rclone", "about", @remote, "--config", RCLONE_CONF)
    @token = read_token_from_config
    puts @token ? C.green("OK") : C.yellow("using cached")
  end

  # Đọc access token từ rclone config (ưu tiên backend token API)
  def read_token_from_config
    # Thử lấy token mới nhất qua rclone backend
    out, _, st = Open3.capture3("rclone", "backend", "token", @remote, "--config", RCLONE_CONF)
    if st.success? && !out.strip.empty?
      data = JSON.parse(out.strip) rescue nil
      return data["access_token"] if data&.dig("access_token")
    end
    # Fallback: đọc trực tiếp bằng rclone config show để nhắm chính xác remote
    show_out, _, show_st = Open3.capture3("rclone", "config", "show", @remote.chomp(":"), "--config", RCLONE_CONF)
    if show_st.success?
      m = show_out.match(/token\s*=\s*(\{[^\n]+\})/)
      if m
        data = JSON.parse(m[1]) rescue nil
        return data["access_token"] if data&.dig("access_token")
      end
    end
    nil
  rescue
    nil
  end
end
