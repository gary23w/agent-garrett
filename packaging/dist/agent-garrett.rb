class AgentGarrett < Formula
  desc "Desktop AI assistant with local tools, chat and scheduled tasks"
  homepage "https://agent.garrettstimpson.ca/"
  version "1.1.71"
  license "MIT"

  on_macos do
    depends_on macos: :ventura
    on_arm do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.71/agent-garrett-v1.1.71-macos-arm64.zip"
      sha256 "4d944ce65a4f27be1708926e242debeca3037d262e6d2cb10f89b5eec59baddb"
    end
    on_intel do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.71/agent-garrett-v1.1.71-macos-x86_64.zip"
      sha256 "46bc1f3838970b5cb23600b7bfb81faa7df233aefc12bbf54e1c631b83730f0b"
    end
  end

  on_linux do
    on_arm do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.71/agent-garrett-1.1.71-linux-arm64.tar.gz"
      sha256 "e85d34d1fc2dcd69602f6b639afb38f7a823d108da00ab83c5e35d007a7ee0e3"
    end
    on_intel do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.71/agent-garrett-1.1.71-linux-x86_64.tar.gz"
      sha256 "1e6f3eff3b2cae8667557125d05e9995a11452f2321feb81ae4631395c142331"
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
