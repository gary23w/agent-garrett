class AgentGarrett < Formula
  desc "Desktop AI assistant with local tools, chat and scheduled tasks"
  homepage "https://agent.garrettstimpson.ca/"
  version "1.1.73"
  license "MIT"

  on_macos do
    depends_on macos: :ventura
    on_arm do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.73/agent-garrett-v1.1.73-macos-arm64.zip"
      sha256 "f46ebd83203a2a0a70d7b2b4c1f4ec6097f9e704d4e6636c7cecd1c93b8e3021"
    end
    on_intel do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.73/agent-garrett-v1.1.73-macos-x86_64.zip"
      sha256 "1505244b5652ff35f6d7687f569abee4218eb78c267bc66e4e0780de64855a78"
    end
  end

  on_linux do
    on_arm do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.73/agent-garrett-1.1.73-linux-arm64.tar.gz"
      sha256 "bb31316917dc011d44f940bef24aee5060f2d2a4a4621f8daa0dbb4113a19c0f"
    end
    on_intel do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.73/agent-garrett-1.1.73-linux-x86_64.tar.gz"
      sha256 "f2da074a1990439e423bcc3621c745f5f1871b24984e70bf5ec51f2221389a5d"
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
