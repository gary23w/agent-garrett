class AgentGarrett < Formula
  desc "Desktop AI assistant with local tools, chat and scheduled tasks"
  homepage "https://agent.garrettstimpson.ca/"
  version "1.1.56"
  license "MIT"

  on_macos do
    depends_on macos: :ventura
    on_arm do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.56/agent-garrett-v1.1.56-macos-arm64.zip"
      sha256 "4e0b657d4069407f3d839684a6d478ccd240b78d2e175eb0ebb431cd28bbc4d2"
    end
    on_intel do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.56/agent-garrett-v1.1.56-macos-x86_64.zip"
      sha256 "86966c270b3221739e0fcd538ed38cbb9ecc904081ae3f498d4729fca566fd54"
    end
  end

  on_linux do
    on_arm do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.56/agent-garrett-1.1.56-linux-arm64.tar.gz"
      sha256 "d099c126214f81fd9f6be44573145f7ac4f49b4887b81eaac14d99e2266ad993"
    end
    on_intel do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.56/agent-garrett-1.1.56-linux-x86_64.tar.gz"
      sha256 "4da954493f6d0a64608d0a93a2510c14b8e85f4604a59da9562b1ec0095d5137"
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
