class AgentGarrett < Formula
  desc "Desktop AI assistant with local tools, chat and scheduled tasks"
  homepage "https://agent.garrettstimpson.ca/"
  version "1.1.68"
  license "MIT"

  on_macos do
    depends_on macos: :ventura
    on_arm do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.68/agent-garrett-v1.1.68-macos-arm64.zip"
      sha256 "13e1f203b3b5dbcd37f2a56a14bd9b08791d17f3986ec3f959bd9ec8427d30fe"
    end
    on_intel do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.68/agent-garrett-v1.1.68-macos-x86_64.zip"
      sha256 "384e6174a1a882f5aae87c28b800351965b2625d43ca1dbad36984c0540a648a"
    end
  end

  on_linux do
    on_arm do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.68/agent-garrett-1.1.68-linux-arm64.tar.gz"
      sha256 "3e643106375918b4a9f1f69d1e78f268ab297d13695572e78f77f2854485ddac"
    end
    on_intel do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.68/agent-garrett-1.1.68-linux-x86_64.tar.gz"
      sha256 "8b318bb796a4f8664887dac59bc458edf86ae6acceeadd918e0e78e39a3de84e"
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
