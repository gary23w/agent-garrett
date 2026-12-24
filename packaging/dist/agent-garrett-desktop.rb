cask "agent-garrett-desktop" do
  version "1.1.69"
  sha256 arm:          "41efd12f947cdceea082c1497ed34388c001d72dc7333ef5038d6164f9f1c391",
         intel:        "41efd12f947cdceea082c1497ed34388c001d72dc7333ef5038d6164f9f1c391",
         arm64_linux:  "eab7914f3df4d48ef42295a252e995a65cc147bcd67869ba6131fdea854309cc",
         x86_64_linux: "2af89b8f15615e1b9e65542b0121a1b5f4d3d7a516f72e9e80723e92da2f3f9d"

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
