/// A single proof-of-work photo attached to a finished job.
///
/// `url` is the renderable signed image URL (null on older backends).
class DispatchJobPhoto {
  DispatchJobPhoto({
    required this.id,
    required this.filename,
    this.url,
  });

  final int id;
  final String filename;
  final String? url;

  factory DispatchJobPhoto.fromJson(Map<String, dynamic> json) {
    return DispatchJobPhoto(
      id: (json['id'] as num).toInt(),
      filename: json['photo']?.toString() ?? '',
      url: json['url']?.toString(),
    );
  }
}

/// One section of an ORMECO job's details ("Detail", "Changes", "Action"),
/// from `external_details` — the same fields the web board's job drawer shows.
class DispatchJobDetailSection {
  DispatchJobDetailSection({required this.heading, required this.fields});

  final String heading;
  final List<({String label, String value})> fields;

  factory DispatchJobDetailSection.fromJson(Map<String, dynamic> json) {
    final rawFields = json['fields'];
    return DispatchJobDetailSection(
      heading: json['heading']?.toString() ?? '',
      fields: rawFields is List
          ? rawFields
              .whereType<Map<String, dynamic>>()
              .map((f) => (
                    label: f['label']?.toString() ?? '',
                    value: f['value']?.toString() ?? '',
                  ))
              .toList(growable: false)
          : const [],
    );
  }
}

/// Job entity from `/jobs/today` and `/jobs/{id}`.
///
/// Status semantics:
///   null → assigned, not yet started
///   1    → on-the-way (rider called /start)
///   2    → finished
///   3    → reschedule pending (admin action; read-only for rider)
class DispatchJob {
  DispatchJob({
    required this.id,
    required this.jobName,
    this.status,
    this.externalStatus,
    this.externalStatusLabel,
    this.jobDate,
    this.address,
    this.lat,
    this.lng,
    this.routeId,
    this.routeOrder,
    this.scheduledArrival,
    this.actualArrival,
    this.finishWhen,
    this.createdAt,
    this.customer,
    this.serviceType,
    this.notes,
    this.meterNumber,
    this.photos,
    this.externalDetails = const [],
  });

  final int id;
  final String jobName;
  final int? status;

  /// ORMECO's own status (e.g. `has_problem`) and its display label (e.g.
  /// "Has problem"). Null for our own jobs and on older backends.
  final String? externalStatus;
  final String? externalStatusLabel;
  final String? jobDate;
  final String? address;
  final double? lat;
  final double? lng;
  final int? routeId;
  final int? routeOrder;
  final String? scheduledArrival;
  final String? actualArrival;
  final String? finishWhen;
  final String? createdAt;
  final String? customer;
  final String? serviceType;
  final String? notes;
  final String? meterNumber;

  /// `null` on the today list, possibly-empty list on the detail/finish view.
  final List<DispatchJobPhoto>? photos;

  /// ORMECO job details; empty for our own jobs and on older backends. When
  /// present, [notes] is null — the backend moved its text into these.
  final List<DispatchJobDetailSection> externalDetails;

  /// ORMECO's free-text notes (Remarks, Action taken, Additional info), in
  /// detail order and non-empty only. Its feed has no "reason" field for a
  /// flag; these are the closest thing, so the panel shows them beside it.
  List<({String label, String value})> get externalNotes => [
        for (final section in externalDetails)
          for (final f in section.fields)
            if (_noteLabels.contains(f.label) && f.value.trim().isNotEmpty) f,
      ];

  static const _noteLabels = {'Remarks', 'Action taken', 'Additional info'};

  bool get isAssigned => status == null;
  bool get isOnTheWay => status == 1;
  bool get isFinished => status == 2;
  bool get isReschedulePending => status == 3;

  factory DispatchJob.fromJson(Map<String, dynamic> json) {
    final rawPhotos = json['photos'];
    List<DispatchJobPhoto>? photos;
    if (rawPhotos is List) {
      photos = rawPhotos
          .whereType<Map<String, dynamic>>()
          .map(DispatchJobPhoto.fromJson)
          .toList(growable: false);
    }
    final rawDetails = json['external_details'];
    return DispatchJob(
      id: (json['id'] as num).toInt(),
      jobName: json['job_name']?.toString() ?? 'Untitled job',
      status: (json['status'] as num?)?.toInt(),
      externalStatus: json['external_status']?.toString(),
      externalStatusLabel: json['external_status_label']?.toString(),
      jobDate: json['job_date']?.toString(),
      address: json['address']?.toString(),
      lat: (json['lat'] as num?)?.toDouble(),
      lng: (json['lng'] as num?)?.toDouble(),
      routeId: (json['route_id'] as num?)?.toInt(),
      routeOrder: (json['route_order'] as num?)?.toInt(),
      scheduledArrival: json['scheduled_arrival']?.toString(),
      actualArrival: json['actual_arrival']?.toString(),
      finishWhen: json['finish_when']?.toString(),
      createdAt: json['created_at']?.toString(),
      customer: json['customer']?.toString() ?? json['customer_name']?.toString(),
      serviceType: json['service_type']?.toString() ?? json['service']?.toString(),
      notes: json['notes']?.toString(),
      meterNumber: json['meter_number']?.toString(),
      photos: photos,
      externalDetails: rawDetails is List
          ? rawDetails
              .whereType<Map<String, dynamic>>()
              .map(DispatchJobDetailSection.fromJson)
              .where((s) => s.fields.isNotEmpty)
              .toList(growable: false)
          : const [],
    );
  }
}

/// The stop number shown for [job], given the rider's [open] (unfinished)
/// jobs: its route order, or, for a job without one, numbered on from the
/// highest route order among them. Its position alone can repeat a route
/// order once finished stops are hidden.
int dispatchStopNumber(DispatchJob job, Iterable<DispatchJob> open) {
  final order = job.routeOrder;
  if (order != null) return order;
  var last = 0, position = 0, found = false;
  for (final j in open) {
    final o = j.routeOrder;
    if (o != null) {
      if (o > last) last = o;
    } else if (!found) {
      position++;
      found = j.id == job.id;
    }
  }
  return last + position;
}
