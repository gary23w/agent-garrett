cask "agent-garrett-desktop" do
  version "1.1.78"
  sha256 arm:          "7928aed99953dd08ff754ce2158f3e2547b4b0e8445693d45035237fcd673ba9",
         intel:        "7928aed99953dd08ff754ce2158f3e2547b4b0e8445693d45035237fcd673ba9",
         arm64_linux:  "9e304ef1d541c26d10fbfec040d44aaa02564bf513f62689067c799610f68d1b",
         x86_64_linux: "e53f26c38fe9ab28f8d482144483eb494bde950e9362660da6b42af1beb73787"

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
