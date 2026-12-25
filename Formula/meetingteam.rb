class Meetingteam < Formula
  desc "Meeting recorder: detects calls, records, local Whisper transcript, summary"
  homepage "https://github.com/tbelbek/homebrew-meetingteam"
  url "https://github.com/tbelbek/homebrew-meetingteam.git", using: :git, tag: "v0.2.1"
  version "0.2.1"

  depends_on :macos
  depends_on "uv"

  def install
    system "swift", "build", "-c", "release", "--disable-sandbox"
    libexec.install ".build/release/meetingteam"
    libexec.install "Resources/Info.plist", "Resources/AppIcon.icns", "Resources/AppIcon.png"
    libexec.install "scripts/make-signing-identity.sh", "stt/stt_server.py"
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
        meetingteam-setup                  # builds the signed app, starts it, installs + signs in Claude Code if needed
        brew services start meetingteam    # local speech engine (downloads a ~0.5 GB model once)
    EOS
  end

  test do
    assert_predicate libexec/"meetingteam", :executable?
  end
end
