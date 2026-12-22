class AgentGarrett < Formula
  desc "Desktop AI assistant with local tools, chat and scheduled tasks"
  homepage "https://agent.garrettstimpson.ca/"
  version "1.1.65"
  license "MIT"

  on_macos do
    depends_on macos: :ventura
    on_arm do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.65/agent-garrett-v1.1.65-macos-arm64.zip"
      sha256 "1f729e0585f8b18b3248f090d149a4833e111aa50c18b64e61f1b2e53d2de182"
    end
    on_intel do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.65/agent-garrett-v1.1.65-macos-x86_64.zip"
      sha256 "b5dcfbf21a15face842279874b1568fb180fd1ef8c89c5f22d2e0f2ab7fb3334"
    end
  end

  on_linux do
    on_arm do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.65/agent-garrett-1.1.65-linux-arm64.tar.gz"
      sha256 "a604878a4552883bf914d4b34cca3521293152cf3f0a084ef3c478900f50bd10"
    end
    on_intel do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.65/agent-garrett-1.1.65-linux-x86_64.tar.gz"
      sha256 "8bb01b38d7df0febc36c3ce97a211a13a38a7acffaef6bad16a5dcc6692d6c3e"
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
