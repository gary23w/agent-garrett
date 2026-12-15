class AgentGarrett < Formula
  desc "Desktop AI assistant with local tools, chat and scheduled tasks"
  homepage "https://agent.garrettstimpson.ca/"
  version "1.1.58"
  license "MIT"

  on_macos do
    depends_on macos: :ventura
    on_arm do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.58/agent-garrett-v1.1.58-macos-arm64.zip"
      sha256 "eea45d5e8a4906098bc74acfc6499b8a0a1fb03431a17a3fb7154ed797e4194b"
    end
    on_intel do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.58/agent-garrett-v1.1.58-macos-x86_64.zip"
      sha256 "520260ecad865f5cceb9177d3381aea7ad718f85a0a388e691ac4c6aeb438b89"
    end
  end

  on_linux do
    on_arm do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.58/agent-garrett-1.1.58-linux-arm64.tar.gz"
      sha256 "deeee7b594e98d74408095ef8c093f7615d540088311a7e9f8c8e9b1b91437f4"
    end
    on_intel do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.58/agent-garrett-1.1.58-linux-x86_64.tar.gz"
      sha256 "1ec1a5b8e984f73a68dbab8404975952ce839a03689a68971a80414817716f76"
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
