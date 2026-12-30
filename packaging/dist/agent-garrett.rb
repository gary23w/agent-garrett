class AgentGarrett < Formula
  desc "Desktop AI assistant with local tools, chat and scheduled tasks"
  homepage "https://agent.garrettstimpson.ca/"
  version "1.1.79"
  license "MIT"

  on_macos do
    depends_on macos: :ventura
    on_arm do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.79/agent-garrett-v1.1.79-macos-arm64.zip"
      sha256 "a7205cedeed63e09a6902a945b90dc8565e89cf9fe021f68441925e90b8213f2"
    end
    on_intel do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.79/agent-garrett-v1.1.79-macos-x86_64.zip"
      sha256 "83a067059ba02544432ab4ef609ba337a34907ad4be6f2472ed8e733b3664340"
    end
  end

  on_linux do
    on_arm do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.79/agent-garrett-1.1.79-linux-arm64.tar.gz"
      sha256 "915b4232d3e6278d39e9d9cdc1087bbad36c1ae6d89cb915f704f9f1ce175c5d"
    end
    on_intel do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.79/agent-garrett-1.1.79-linux-x86_64.tar.gz"
      sha256 "7f085d930108f5eb1ebb96bf33236112089933b13b048cb3cab0735a677de5bb"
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
