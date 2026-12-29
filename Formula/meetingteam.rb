class Meetingteam < Formula
  desc "Meeting recorder: detects calls, records, local Whisper transcript, summary"
  homepage "https://github.com/tbelbek/homebrew-meetingteam"
  url "https://github.com/tbelbek/homebrew-meetingteam.git", using: :git, tag: "v0.2.3"
  version "0.2.3"

  depends_on arch: :arm64
  depends_on macos: :sequoia
  depends_on "uv"

  # The prebuilt app. It stays zipped: Homebrew would touch, and so break, the signature of a program it can see.
  resource "app" do
    url "https://github.com/tbelbek/homebrew-meetingteam/releases/download/v0.2.3/meetingteam-0.2.3.zip", using: :nounzip
    sha256 "61431c01bcd909ba02d9b8a3a061ca5ff8dc40c8c087ffd615c70d4a906a8779"
  end

  def install
    resource("app").stage { libexec.install Dir["*.zip"].first => "meetingteam-app.zip" }
    libexec.install "stt/stt_server.py"
    bin.install "scripts/meetingteam-setup", "scripts/meetingteam-stt"
  end

  service do
    run [opt_bin/"meetingteam-stt"]
    keep_alive true
    log_path var/"log/meetingteam-stt.log"
    error_log_path var/"log/meetingteam-stt.log"
  end

  def caveats
    <<~EOS
      Finish the install:
        meetingteam-setup                  # puts the app in ~/Applications, starts it, installs + signs in Claude Code if needed
        brew services start meetingteam    # local speech engine (downloads a ~0.5 GB model once)
    EOS
  end

  test do
    assert_path_exists libexec/"meetingteam-app.zip"
  end
end
