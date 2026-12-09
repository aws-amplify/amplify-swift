//
// Copyright Amazon.com Inc. or its affiliates.
// All Rights Reserved.
//
// SPDX-License-Identifier: Apache-2.0
//

import Amplify
import AWSPluginsCore
import Foundation
@_spi(InternalAWSPinpoint) import InternalAWSPinpoint

public extension AWSPinpointAnalyticsPlugin {
    /// Configures AWSPinpointAnalyticsPlugin with the specified configuration.
    ///
    /// This method will be invoked as part of the Amplify configuration flow.
    ///
    /// - Parameter configuration: The configuration specified for this plugin
    /// - Throws:
    ///   - PluginError.pluginConfigurationError: If one of the configuration values is invalid or empty
    func configure(using configuration: Any?) throws {
        let pluginConfiguration: AWSPinpointAnalyticsPluginConfiguration
        if let config = configuration as? AmplifyOutputsData {
            if let configuredOptions = options {
                pluginConfiguration = try AWSPinpointAnalyticsPluginConfiguration(config, options: configuredOptions)
            } else {
                let defaultOptions = AWSPinpointAnalyticsPlugin.Options.default
                options = defaultOptions
                pluginConfiguration = try AWSPinpointAnalyticsPluginConfiguration(config, options: defaultOptions)
            }
        } else if let config = configuration as? JSONValue {
            pluginConfiguration = try AWSPinpointAnalyticsPluginConfiguration(config, options)
            options = pluginConfiguration.options
        } else {
            throw PluginError.pluginConfigurationError(
                AnalyticsPluginErrorConstant.decodeConfigurationError.errorDescription,
                AnalyticsPluginErrorConstant.decodeConfigurationError.recoverySuggestion
            )
        }

        try configure(using: pluginConfiguration)
    }

    /// Configure AWSPinpointAnalyticsPlugin programatically using AWSPinpointAnalyticsPluginConfiguration
    func configure(using configuration: AWSPinpointAnalyticsPluginConfiguration) throws {
        log.warn(PinpointEndOfSupport.configurationWarning)
        let pinpoint = try AWSPinpointFactory.sharedPinpoint(
            appId: configuration.appId,
            region: configuration.region
        )

        configure(pinpoint: pinpoint)
    }

    // MARK: Internal

    /// Internal configure method to set the properties of the plugin
    internal func configure(pinpoint: AWSPinpointBehavior) {
        self.pinpoint = pinpoint
    }
}
