import 'package:json_annotation/json_annotation.dart';

part 'fcm.g.dart';

@JsonSerializable(fieldRename: FieldRename.snake, explicitToJson: true)
class AdminFcm {
  final bool enabled;
  final bool useOfficial;
  final String tokenUrl;
  final String? projectId;
  final String? privateKey;
  final String? clientEmail;

  AdminFcm(
      {this.enabled = true,
      this.useOfficial = false,
      this.tokenUrl = "https://oauth2.googleapis.com/token",
      this.projectId,
      this.privateKey,
      this.clientEmail});

  factory AdminFcm.fromJson(Map<String, dynamic> json) =>
      _$AdminFcmFromJson(json);

  Map<String, dynamic> toJson() => _$AdminFcmToJson(this);
}
