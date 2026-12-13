class AgentGarrett < Formula
  desc "Desktop AI assistant with local tools, chat and scheduled tasks"
  homepage "https://agent.garrettstimpson.ca/"
  version "1.1.53"
  license "MIT"

  on_macos do
    depends_on macos: :ventura
    on_arm do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.53/agent-garrett-v1.1.53-macos-arm64.zip"
      sha256 "5e8bf52a4953e1b58e5cc90fbcc42d6f0a076fa42b286e649a1df8a9494ee422"
    end
    on_intel do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.53/agent-garrett-v1.1.53-macos-x86_64.zip"
      sha256 "e2d1a81e212ddf0f8f8cd856875151a44afd5a0fdc8acc52d8fd4228a4c613af"
    end
  end

  on_linux do
    on_arm do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.53/agent-garrett-1.1.53-linux-arm64.tar.gz"
      sha256 "3e8a2cf1ee74233b7fbad39c3d795286dda627cb3afbb46f3fd514c6c3f84dd5"
    end
    on_intel do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.53/agent-garrett-1.1.53-linux-x86_64.tar.gz"
      sha256 "ec9b9b12e2db297372b468bb37c4ae2f005fe0ebe159257bce7ddf6116d7f90f"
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
