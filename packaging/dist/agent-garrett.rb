class AgentGarrett < Formula
  desc "Desktop AI assistant with local tools, chat and scheduled tasks"
  homepage "https://agent.garrettstimpson.ca/"
  version "1.1.69"
  license "MIT"

  on_macos do
    depends_on macos: :ventura
    on_arm do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.69/agent-garrett-v1.1.69-macos-arm64.zip"
      sha256 "5c9ac9b736c3ce05470921128e18d720d0902693d4d2d2296a1c4c3c7ade6505"
    end
    on_intel do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.69/agent-garrett-v1.1.69-macos-x86_64.zip"
      sha256 "27fc9dec2daab9350eed1875e546f17334bca9b50d3abc854ebf9d49c8e50479"
    end
  end

  on_linux do
    on_arm do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.69/agent-garrett-1.1.69-linux-arm64.tar.gz"
      sha256 "a0ffa6372178df1086e85c3003997ea1a03fdc8e3597aa2abe4ceb2b38647e00"
    end
    on_intel do
      url "https://github.com/gary23w/agent-garrett/releases/download/v1.1.69/agent-garrett-1.1.69-linux-x86_64.tar.gz"
      sha256 "f9cd5a0a87cfbe5308de7cd4f29f2f234ded02dc61ab34c92b6906e5f8cd82b4"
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
