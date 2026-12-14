class AgentGarrett < Formula
  desc "Desktop AI assistant with local tools, chat and scheduled tasks"
  homepage "https://agent.garrettstimpson.ca/"
  version "1.1.55"
  license "MIT"

  on_macos do
    depends_on macos: :ventura
    on_arm do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.55/agent-garrett-v1.1.55-macos-arm64.zip"
      sha256 "07e11204a15f3dcb574a6a9d011f7a0ad81d52a3f12129811e3e466777157a43"
    end
    on_intel do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.55/agent-garrett-v1.1.55-macos-x86_64.zip"
      sha256 "9616661ab2240b603336390fea3bd314949ba0ae1e14f6fcefbca838618abc24"
    end
  end

  on_linux do
    on_arm do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.55/agent-garrett-1.1.55-linux-arm64.tar.gz"
      sha256 "8be23b57e2434ad85f22a563344c5fb6fe5c94b4556e5ccc1047d605e2aecb64"
    end
    on_intel do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.55/agent-garrett-1.1.55-linux-x86_64.tar.gz"
      sha256 "c60aab976f060a7f49778f2174e472ffea63aa5775c240f874dab4a0c796113d"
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
