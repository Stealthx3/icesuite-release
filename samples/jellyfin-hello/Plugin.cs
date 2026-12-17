using MediaBrowser.Common.Configuration;
using MediaBrowser.Common.Plugins;
using MediaBrowser.Model.Plugins;
using MediaBrowser.Model.Serialization;

namespace IceSuite.Sample.Hello;

/// <summary>The sample plugin's (empty) configuration.</summary>
public class PluginConfiguration : BasePluginConfiguration
{
}

/// <summary>A plugin that does nothing but load: proof that a build from jellyfin-plugin.yml installs.</summary>
public class Plugin : BasePlugin<PluginConfiguration>
{
    /// <summary>The sample's fixed GUID (also in tools/test-jellyfin-install.sh).</summary>
    public static readonly Guid PluginId = Guid.Parse("5a3c0e1d-7b42-4f6e-9d18-2c4b6a8e0f13");

    /// <summary>Initializes the plugin; Jellyfin creates it.</summary>
    /// <param name="applicationPaths">Jellyfin's paths.</param>
    /// <param name="xmlSerializer">Serializer for the plugin's configuration.</param>
    public Plugin(IApplicationPaths applicationPaths, IXmlSerializer xmlSerializer)
        : base(applicationPaths, xmlSerializer)
    {
    }

    /// <inheritdoc />
    public override string Name => "IceSuite Hello";

    /// <inheritdoc />
    public override Guid Id => PluginId;

    /// <inheritdoc />
    public override string Description => "IceSuite's sample plugin for release tests.";
}
