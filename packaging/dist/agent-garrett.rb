class AgentGarrett < Formula
  desc "Desktop AI assistant with local tools, chat and scheduled tasks"
  homepage "https://agent.garrettstimpson.ca/"
  version "1.1.64"
  license "MIT"

  on_macos do
    depends_on macos: :ventura
    on_arm do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.64/agent-garrett-v1.1.64-macos-arm64.zip"
      sha256 "251f9ef061d7208e765c36799f817ae71a034663f4d80ffdd733daa0a177f6cd"
    end
    on_intel do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.64/agent-garrett-v1.1.64-macos-x86_64.zip"
      sha256 "408d97b692ff56f3a7d2984e92ca79d2811de4993e560abfa4cb98582d2d71fe"
    end
  end

  on_linux do
    on_arm do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.64/agent-garrett-1.1.64-linux-arm64.tar.gz"
      sha256 "3ace165ca3acf866c5529793f21da929f832491dc87f478f5a4abc414304dee6"
    end
    on_intel do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.64/agent-garrett-1.1.64-linux-x86_64.tar.gz"
      sha256 "ce405f3a758b8f2553848244e029ad28f9c935d57faeef7b002ada57fb832fbd"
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
