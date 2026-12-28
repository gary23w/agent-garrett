class AgentGarrett < Formula
  desc "Desktop AI assistant with local tools, chat and scheduled tasks"
  homepage "https://agent.garrettstimpson.ca/"
  version "1.1.77"
  license "MIT"

  on_macos do
    depends_on macos: :ventura
    on_arm do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.77/agent-garrett-v1.1.77-macos-arm64.zip"
      sha256 "3d5538469221255d152da706b2d58dde8f36111b4f3be3de4be01fef4bec118d"
    end
    on_intel do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.77/agent-garrett-v1.1.77-macos-x86_64.zip"
      sha256 "10d4a1485407aec248d153f7a249d65a4ecbc65a1edeae8d92537992014afd67"
    end
  end

  on_linux do
    on_arm do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.77/agent-garrett-1.1.77-linux-arm64.tar.gz"
      sha256 "ce5ae0e2c43078d61be3e7ba852c49f34bbe7baff1891862f4cb10f58646e614"
    end
    on_intel do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.77/agent-garrett-1.1.77-linux-x86_64.tar.gz"
      sha256 "364a8f10d457bdcf955811beb6e97cac229231a9e13c8737cfe6504a0521ebae"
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
