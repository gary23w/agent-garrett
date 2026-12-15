class AgentGarrett < Formula
  desc "Desktop AI assistant with local tools, chat and scheduled tasks"
  homepage "https://agent.garrettstimpson.ca/"
  version "1.1.57"
  license "MIT"

  on_macos do
    depends_on macos: :ventura
    on_arm do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.57/agent-garrett-v1.1.57-macos-arm64.zip"
      sha256 "7b206df707f59b3206caa2f1b84a2e57b827c7245831cc1c1578c5f5ae6ff8b6"
    end
    on_intel do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.57/agent-garrett-v1.1.57-macos-x86_64.zip"
      sha256 "3a9cbafd1fe124fcc07d6f8160c53c44210aaa4c73910e8b91223841c42ff6cf"
    end
  end

  on_linux do
    on_arm do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.57/agent-garrett-1.1.57-linux-arm64.tar.gz"
      sha256 "5a4cf71d1fc6ab7ed8014c457c8a24d5470d703208126e5ab731c080f55c5502"
    end
    on_intel do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.57/agent-garrett-1.1.57-linux-x86_64.tar.gz"
      sha256 "dfd13a4b87840686037b20a99fbb54926eb4b36fe631855549cfab1066707cee"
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
