class Charon < Formula
  desc "Terminal HTTP/HTTPS intercepting proxy and resilience testing tool"
  homepage "https://github.com/frank3lly/Charon"
  version "1.0.0"
  license "MIT"

  on_macos do
    if Hardware::CPU.arm?
      url "https://github.com/frank3lly/Charon/releases/download/v#{version}/charon-#{version}-aarch64-macos.tar.gz"
      sha256 "UPDATE_FROM_CHECKSUMS_TXT_aarch64-macos"
    else
      url "https://github.com/frank3lly/Charon/releases/download/v#{version}/charon-#{version}-x86_64-macos.tar.gz"
      sha256 "UPDATE_FROM_CHECKSUMS_TXT_x86_64-macos"
    end
  end

  on_linux do
    if Hardware::CPU.arm?
      url "https://github.com/frank3lly/Charon/releases/download/v#{version}/charon-#{version}-aarch64-linux.tar.gz"
      sha256 "UPDATE_FROM_CHECKSUMS_TXT_aarch64-linux"
    else
      url "https://github.com/frank3lly/Charon/releases/download/v#{version}/charon-#{version}-x86_64-linux.tar.gz"
      sha256 "UPDATE_FROM_CHECKSUMS_TXT_x86_64-linux"
    end
  end

  def install
    target = "#{Hardware::CPU.arm? ? "aarch64" : "x86_64"}-#{OS.mac? ? "macos" : "linux"}"
    dir = "charon-#{version}-#{target}"
    bin.install "#{dir}/charon" => "charon"
    man1.install "#{dir}/charon.1"
  end

  test do
    assert_match "charon #{version}", shell_output("#{bin}/charon --version")
  end
end
