// GENERATED CODE - DO NOT MODIFY BY HAND

part of 'app_config.dart';

// **************************************************************************
// JsonSerializableGenerator
// **************************************************************************

AppConfig _$AppConfigFromJson(Map<String, dynamic> json) => AppConfig(
      arweaveGatewayUrl: json['defaultArweaveGatewayUrl'] as String?,
      arweaveGatewayForDataRequest:
          json['defaultArweaveGatewayForDataRequest'] == null
              ? const SelectedGateway(
                  label: 'Turbo Gateway', url: 'https://turbo-gateway.com')
              : SelectedGateway.fromJson(
                  json['defaultArweaveGatewayForDataRequest']
                      as Map<String, dynamic>),
      useTurboUpload: json['useTurboUpload'] as bool? ?? false,
      useTurboPayment: json['useTurboPayment'] as bool? ?? false,
      defaultTurboUploadUrl: json['defaultTurboUploadUrl'] as String?,
      defaultTurboPaymentUrl: json['defaultTurboPaymentUrl'] as String?,
      allowedDataItemSizeForTurbo: json['allowedDataItemSizeForTurbo'] as int,
      autoSyncIntervalInSeconds:
          json['autoSyncIntervalInSeconds'] as int? ?? 5 * 60,
      enableSyncFromSnapshot: json['enableSyncFromSnapshot'] as bool? ?? true,
      enableSyncFromDriveState:
          json['enableSyncFromDriveState'] as bool? ?? false,
      enableDriveStatePublishing:
          json['enableDriveStatePublishing'] as bool? ?? false,
      enableArNS: json['enableArNS'] as bool? ?? false,
      arnsPlaceholderTxId: json['arnsPlaceholderTxId'] as String?,
      publicationViewer: json['publicationViewer'] as String? ?? 'ardrive',
      publicationGatewayUrl:
          json['publicationGatewayUrl'] as String? ?? 'https://ardrive.net',
      stripePublishableKey: json['stripePublishableKey'] as String,
      autoSync: json['autoSync'] as bool? ?? true,
      uploadThumbnails: json['uploadThumbnails'] as bool? ?? true,
      compressDeployments: json['compressDeployments'] as bool? ?? false,
      argon2idDriveKeys: json['argon2idDriveKeys'] as bool? ?? false,
      driveKeyVersions: json['driveKeyVersions'] as bool? ?? false,
      configVersion: json['configVersion'] as int?,
      solanaRpcUrl: json['solanaRpcUrl'] as String?,
      solanaCoreProgramId: json['solanaCoreProgramId'] as String?,
      solanaGarProgramId: json['solanaGarProgramId'] as String?,
      solanaArnsProgramId: json['solanaArnsProgramId'] as String?,
      solanaAntProgramId: json['solanaAntProgramId'] as String?,
      maxConcurrentDataFetches: json['maxConcurrentDataFetches'] as int? ?? 5,
    );

Map<String, dynamic> _$AppConfigToJson(AppConfig instance) => <String, dynamic>{
      'defaultArweaveGatewayUrl': instance.arweaveGatewayUrl,
      'defaultArweaveGatewayForDataRequest':
          instance.arweaveGatewayForDataRequest,
      'useTurboUpload': instance.useTurboUpload,
      'useTurboPayment': instance.useTurboPayment,
      'defaultTurboUploadUrl': instance.defaultTurboUploadUrl,
      'defaultTurboPaymentUrl': instance.defaultTurboPaymentUrl,
      'allowedDataItemSizeForTurbo': instance.allowedDataItemSizeForTurbo,
      'autoSyncIntervalInSeconds': instance.autoSyncIntervalInSeconds,
      'enableSyncFromSnapshot': instance.enableSyncFromSnapshot,
      'enableSyncFromDriveState': instance.enableSyncFromDriveState,
      'enableDriveStatePublishing': instance.enableDriveStatePublishing,
      'enableArNS': instance.enableArNS,
      'arnsPlaceholderTxId': instance.arnsPlaceholderTxId,
      'publicationViewer': instance.publicationViewer,
      'publicationGatewayUrl': instance.publicationGatewayUrl,
      'stripePublishableKey': instance.stripePublishableKey,
      'autoSync': instance.autoSync,
      'uploadThumbnails': instance.uploadThumbnails,
      'compressDeployments': instance.compressDeployments,
      'argon2idDriveKeys': instance.argon2idDriveKeys,
      'driveKeyVersions': instance.driveKeyVersions,
      'configVersion': instance.configVersion,
      'solanaRpcUrl': instance.solanaRpcUrl,
      'solanaCoreProgramId': instance.solanaCoreProgramId,
      'solanaGarProgramId': instance.solanaGarProgramId,
      'solanaArnsProgramId': instance.solanaArnsProgramId,
      'solanaAntProgramId': instance.solanaAntProgramId,
      'maxConcurrentDataFetches': instance.maxConcurrentDataFetches,
    };
