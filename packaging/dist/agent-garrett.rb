class AgentGarrett < Formula
  desc "Desktop AI assistant with local tools, chat and scheduled tasks"
  homepage "https://agent.garrettstimpson.ca/"
  version "1.1.62"
  license "MIT"

  on_macos do
    depends_on macos: :ventura
    on_arm do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.62/agent-garrett-v1.1.62-macos-arm64.zip"
      sha256 "69bd3b9b3f06a2d36f3decb5e86b092fc5ea786d6990a39cfb12695aaa438550"
    end
    on_intel do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.62/agent-garrett-v1.1.62-macos-x86_64.zip"
      sha256 "0995e83c4298dd53ecf420b100643907c0d8c4c7c2377f934830cbc608361661"
    end
  end

  on_linux do
    on_arm do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.62/agent-garrett-1.1.62-linux-arm64.tar.gz"
      sha256 "b4dd8c648f77d08dd16a5f4d482271cc1c5ef6eb3913daf7d6259506048f0118"
    end
    on_intel do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.62/agent-garrett-1.1.62-linux-x86_64.tar.gz"
      sha256 "99624389da923791ff3a262752260ca85c0636f6c5b48a3173108b8483daea9f"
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
