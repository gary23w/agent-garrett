class AgentGarrett < Formula
  desc "Desktop AI assistant with local tools, chat and scheduled tasks"
  homepage "https://agent.garrettstimpson.ca/"
  version "1.1.59"
  license "MIT"

  on_macos do
    depends_on macos: :ventura
    on_arm do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.59/agent-garrett-v1.1.59-macos-arm64.zip"
      sha256 "7bb574c8c2d477e573b9e813377a9c566cc9c7bce438aa7b8d636bb660b04820"
    end
    on_intel do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.59/agent-garrett-v1.1.59-macos-x86_64.zip"
      sha256 "ca9c903da6ac84a143edca638a423ea6c1384b8f91a10598cd84bc2edede6d5d"
    end
  end

  on_linux do
    on_arm do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.59/agent-garrett-1.1.59-linux-arm64.tar.gz"
      sha256 "db5ec18c6a0b1e17728758083dd730a9aa0453465c685ab1abf0e10dc50d8383"
    end
    on_intel do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.59/agent-garrett-1.1.59-linux-x86_64.tar.gz"
      sha256 "22f0efb9ff697383ccea67c31fd2ec3cbe33718b15e6591bc00c6fd194bebaf6"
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
