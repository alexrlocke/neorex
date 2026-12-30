class Neorex < Formula
  desc "Rex-native frontend for Neovim"
  homepage "https://github.com/alexrlocke/neorex"
  license "MIT"

  depends_on "neovim"

  # Edit this in neorex's repo, at .github/homebrew/neorex.rb: each release copies
  # it to the tap and sets the version in each url and the sha256 after it.
  on_macos do
    on_arm do
      url "https://github.com/alexrlocke/neorex/releases/download/v0.3.4/neorex-aarch64-macos.tar.gz"
      sha256 "8d19fdc259a43ba8b78773b41217e7712fd216d2e03ef64441fdf891c33cc41d"
    end
    on_intel do
      url "https://github.com/alexrlocke/neorex/releases/download/v0.3.4/neorex-x86_64-macos.tar.gz"
      sha256 "18664c21f9d368bcd613163e66f5ddbab902faeeddca9bcd6b3fc732eefbd9ad"
    end
  end

  on_linux do
    on_arm do
      url "https://github.com/alexrlocke/neorex/releases/download/v0.3.4/neorex-aarch64-linux.tar.gz"
      sha256 "c7106b62f5e7c31ede032d4c68ac99f37a56d02e384fb2d57018535f97aa1ab2"
    end
    on_intel do
      url "https://github.com/alexrlocke/neorex/releases/download/v0.3.4/neorex-x86_64-linux.tar.gz"
      sha256 "0267d6e0bea5fe7144d417c5b6fc186b5551f0e5cdfd7867f8db62cc06e8afbf"
    end
  end

  def install
    bin.install "bin/neorex"
    share.install "share/neorex"
  end

  def caveats
    <<~EOS
      neorex runs inside the Rex app: https://www.superlogical.com/rex
      On macOS you can install it with:
        brew install --cask rex-app
      Homebrew's formula named rex is a different program.
    EOS
  end

  test do
    assert_match "usage: neorex", shell_output("#{bin}/neorex --help 2>&1")

    # Neovim, started by neorex through Homebrew's symlink, gets the runtime.
    # debug-events is the way to start it without Rex, but it needs a terminal.
    require "pty"
    ENV["TERM"] = "xterm-256color"
    out = testpath/"runtime"
    lua = "lua vim.fn.writefile({vim.g.neorex_runtime or 'none'}, '#{out}')"
    PTY.open do |terminal, tty|
      tty.winsize = [24, 80]
      pid = spawn(HOMEBREW_PREFIX/"bin/neorex", "debug-events", "--clean", "-c", lua, "-c", "qa!",
                  in: tty, out: tty, err: tty)
      tty.close
      begin
        terminal.read
      rescue Errno::EIO
        # how Linux reports that the terminal closed
      end
      Process.wait(pid)
    end
    assert_equal (pkgshare/"runtime").realpath.to_s, out.read.chomp
    assert_path_exists pkgshare/"runtime/colors/neorex.lua"
  end
end
