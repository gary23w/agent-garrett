cask "agent-garrett-desktop" do
  version "1.1.79"
  sha256 arm:          "42d20ac2c13ade0a7b1c6523a0940978a609789365b5b49c05d422f40d229370",
         intel:        "42d20ac2c13ade0a7b1c6523a0940978a609789365b5b49c05d422f40d229370",
         arm64_linux:  "b0b327eaa9931715ccf61123b54464a4502e6ac1503bd8d787649641e2de171d",
         x86_64_linux: "4482355264888a0d04c4790a81985f57a2953d89d3841a6affd4ac459789f56b"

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
