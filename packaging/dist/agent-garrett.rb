class AgentGarrett < Formula
  desc "Desktop AI assistant with local tools, chat and scheduled tasks"
  homepage "https://agent.garrettstimpson.ca/"
  version "1.1.78"
  license "MIT"

  on_macos do
    depends_on macos: :ventura
    on_arm do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.78/agent-garrett-v1.1.78-macos-arm64.zip"
      sha256 "1479fa08b7c37cb81dcf4f56f15458e44821d8d4a918b40c6d14f7965d248d78"
    end
    on_intel do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.78/agent-garrett-v1.1.78-macos-x86_64.zip"
      sha256 "e894bc1fcc5fda007f3add12cb990fae34668280489380f0788f9d3716f96ea5"
    end
  end

  on_linux do
    on_arm do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.78/agent-garrett-1.1.78-linux-arm64.tar.gz"
      sha256 "d3b4047d0361be52890e79ecc6447ae41261a285518a099118ab102e7902dee9"
    end
    on_intel do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.78/agent-garrett-1.1.78-linux-x86_64.tar.gz"
      sha256 "e9d5a896f0b1ba579f1fa0747c7e4bdda64c38a8d530eecb361e23d172721211"
    end
  end

  def install
    if OS.linux?
      libexec.install "lib/agent-garrett/garrett", "lib/agent-garrett/bin", "lib/agent-garrett/LICENSE"
    else
      libexec.install "garrett", "bin", "LICENSE"
    end
    chmod 0755, libexec/"garrett"
    chmod 0755, libexec/"bin/neuron"
    (bin/"agent-garrett").write <<~SH
      #!/bin/sh
      set -eu
      export NEURON_LOOPS_DATA="${NEURON_LOOPS_DATA:-$HOME/.local/share/garrett/data}"
      case "$NEURON_LOOPS_DATA" in
        /*) ;;
        *) NEURON_LOOPS_DATA="$PWD/$NEURON_LOOPS_DATA" ;;
      esac
      if [ "$#" -eq 0 ] || [ "$1" = --desk ] || [ "$1" = --server-only ]; then
        (umask 077 && mkdir -p "$NEURON_LOOPS_DATA")
        cd "$NEURON_LOOPS_DATA/.."
      fi
      exec "#{libexec}/garrett" "$@"
    SH
  end

  def caveats
    <<~EOS
      Run agent-garrett to open the desktop app. Hosted AI requires an active Agent Garrett plan.
      The default user profile stays in ~/.local/share/garrett/data across Homebrew upgrades.
    EOS
  end

  test do
    ENV["NEURON_LOOPS_DATA"] = (testpath/"test profile").to_s
    assert_match version.to_s, shell_output("#{bin}/agent-garrett --build-version")
    assert_predicate libexec/"bin/neuron", :executable?
    refute_path_exists libexec/"veil-install.txt"
  end
end
