class AgentGarrett < Formula
  desc "Desktop AI assistant with local tools, chat and scheduled tasks"
  homepage "https://agent.garrettstimpson.ca/"
  version "1.1.66"
  license "MIT"

  on_macos do
    depends_on macos: :ventura
    on_arm do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.66/agent-garrett-v1.1.66-macos-arm64.zip"
      sha256 "194b1ff9e083f8703861ab9864f2c8ca4382ee5dbb915b18020d3f6b43784ad6"
    end
    on_intel do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.66/agent-garrett-v1.1.66-macos-x86_64.zip"
      sha256 "d2d85af8e890636982b5c23a2193c37d65c59a535ffc546388715f05f04bdbab"
    end
  end

  on_linux do
    on_arm do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.66/agent-garrett-1.1.66-linux-arm64.tar.gz"
      sha256 "fe6f1abe9b96af9a19445f722cf45c8b6e29b248a0977e1cb45bbf81cbc55af9"
    end
    on_intel do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.66/agent-garrett-1.1.66-linux-x86_64.tar.gz"
      sha256 "709e770940344a686d3a54a7e8e9fcac69eb062852c2921b2c9e64eb608e7475"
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
