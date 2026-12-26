cask "agent-garrett-desktop" do
  version "1.1.71"
  sha256 arm:          "c3213e0c2a78dc6a11bd5f33a2f1b0e280a9266db08f722b34ecc14e5be760cd",
         intel:        "c3213e0c2a78dc6a11bd5f33a2f1b0e280a9266db08f722b34ecc14e5be760cd",
         arm64_linux:  "76f6129e85dc02146f56df419120c5c480565ebe1f163abf3483db09879728ee",
         x86_64_linux: "b718dfe96d1952a942df1ebb9f1bc737e75e3fea3737307a421015ff1c0efc40"

  on_macos do
    url "https://github.com/gary23w/agent-garrett/releases/download/v#{version}/Agent-Garrett-#{version}-universal-macos.zip"
    depends_on macos: :ventura

    app "Agent Garrett.app"
  end
  on_linux do
    cpu = on_arch_conditional arm: "aarch64", intel: "x86_64"
    url "https://github.com/gary23w/agent-garrett/releases/download/v#{version}/Agent-Garrett-#{version}-#{cpu}.AppImage"

    app_image "Agent-Garrett-#{version}-#{cpu}.AppImage", target: "Agent-Garrett.AppImage"
  end

  name "Agent Garrett"
  desc "Desktop AI assistant with local tools, chat and scheduled tasks"
  homepage "https://agent.garrettstimpson.ca/"

  caveats <<~EOS
    Quit Agent Garrett before changing installations. This app shares the
    Homebrew formula's profile in ~/.local/share/garrett/data. Hosted AI
    requires an active plan. Apple has not notarized the Mac application.
    macOS may prevent it from opening.
  EOS
end
