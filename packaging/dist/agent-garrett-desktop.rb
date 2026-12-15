cask "agent-garrett-desktop" do
  version "1.1.59"
  sha256 arm:          "c360cc877a9999d22390a41aee88a572ef2cbdc492d4003c5b77e4b586acb585",
         intel:        "c360cc877a9999d22390a41aee88a572ef2cbdc492d4003c5b77e4b586acb585",
         arm64_linux:  "da991e39c6ac61821559edd1783e7a0daecffaac48dbe1cc35af2ad4d638e510",
         x86_64_linux: "45ad2f0d8019fd1bd3e73d4f91e51ba190463ac0c7e4af681c1f024222b0ce09"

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
