cask "agent-garrett-desktop" do
  version "1.1.68"
  sha256 arm:          "49ddf1422b8bdf1eb7cd969cc21991e9193f70871ccca1d88b2ca2b6d94721f0",
         intel:        "49ddf1422b8bdf1eb7cd969cc21991e9193f70871ccca1d88b2ca2b6d94721f0",
         arm64_linux:  "f736cafb7acf6cca024bee298acea4cada71b4c89616dae6f76982b00620dc7c",
         x86_64_linux: "29e64d2bd548627257b5bf7cdb1bfc1cb89c0b513c39bda56e837788a2a93929"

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
