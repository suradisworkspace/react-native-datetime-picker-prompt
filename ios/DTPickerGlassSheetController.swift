import UIKit

/// iOS 26+ redesign: a floating card, styled after the AirPods pairing popup,
/// rather than the edge-to-edge bottom sheet `DTPickerBottomSheetController`
/// uses on iOS <26. See docs/adr/0005-keyboard-matched-sheet-chrome.md and
/// the `ios26-liquid-glass-design` design note for the full history.
///
/// `iosDisplay` maps to `UIDatePickerStyle.wheels`/`.inline`, except `.time`
/// mode always forces `.wheels` — no calendar to navigate for a time-only
/// picker. See `NitroPickMode.resolvedDatePickerStyle`.
@available(iOS 26, *)
final class DTPickerGlassSheetController: UIViewController, DTPickerSheetPresentable {
  private static let keyboardAnimationOptions = UIView.AnimationOptions(rawValue: 7 << 16)
  private static let keyboardAnimationDuration: TimeInterval = 0.25

  // Backdrop: dim only, no blur — see ADR 0005 for the 15% value.
  private static let overlayBackgroundColor = UIColor { _ in
    UIColor(red: 0, green: 0, blue: 0, alpha: 0.15)
  }

  // Floating-card geometry.
  private static let cardSideMargin: CGFloat = 16
  private static let cardBottomMargin: CGFloat = 16
  private static let cardCornerRadius: CGFloat = 32
  private static let actionBarHeight: CGFloat = 56
  private static let actionBarHorizontalInset: CGFloat = 20
  // Caps the card on very wide safe areas (e.g. an unfolded foldable). Above
  // the widest current iPhone's available width, so it's a no-op today.
  private static let cardMaxWidth: CGFloat = 420

  private let mode: NitroPickMode
  private let minimumDate: Date?
  private let maximumDate: Date?
  private let defaultValue: Date?
  private let timeZone: TimeZone
  private let iosDisplay: NitroIosPickerDisplay?
  private let onCancel: () -> Void
  private let onConfirm: (Date) -> Void

  private let backdropView = UIView()
  private let cardView = UIView()
  private let datePicker = UIDatePicker()
  private var cardBottomConstraint: NSLayoutConstraint!
  private var cardLeadingConstraint: NSLayoutConstraint!
  private var cardWidthConstraint: NSLayoutConstraint!
  private var hasPresented = false
  private var isClosing = false
  private var hasCanceledPhantomSafeArea = false

  /// Last `UIHingeInteraction` status: `.partiallyOpen`/`.fullyOpen`. Plain
  /// bool (not `UIHingeStatus`, which is iOS 27.1+) so availability checks
  /// stay local to where it's set and read.
  private var isHingeOpen = false

  init(
    mode: NitroPickMode,
    minimumDate: Date?,
    maximumDate: Date?,
    defaultValue: Date?,
    timeZone: TimeZone,
    iosDisplay: NitroIosPickerDisplay?,
    onCancel: @escaping () -> Void,
    onConfirm: @escaping (Date) -> Void
  ) {
    self.mode = mode
    self.minimumDate = minimumDate
    self.maximumDate = maximumDate
    self.defaultValue = defaultValue
    self.timeZone = timeZone
    self.iosDisplay = iosDisplay
    self.onCancel = onCancel
    self.onConfirm = onConfirm
    super.init(nibName: nil, bundle: nil)
    modalPresentationStyle = .overFullScreen
  }

  @available(*, unavailable)
  required init?(coder: NSCoder) {
    fatalError("init(coder:) has not been implemented")
  }

  override func viewDidLoad() {
    super.viewDidLoad()
    view.backgroundColor = .clear

    backdropView.backgroundColor = .clear
    backdropView.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(backdropView)
    backdropView.addGestureRecognizer(
      UITapGestureRecognizer(target: self, action: #selector(handleBackdropTap))
    )

    // Foldables: reposition live as the hinge angle changes.
    if #available(iOS 27.1, *) {
      let hingeInteraction = UIHingeInteraction { [weak self] _, update in
        guard let self else { return }
        switch update.hinge?.status {
        case .partiallyOpen, .fullyOpen:
          self.isHingeOpen = true
        default:
          self.isHingeOpen = false
        }
        self.view.setNeedsLayout()
      }
      view.addInteraction(hingeInteraction)
    }

    let overlayView = UIView()
    overlayView.backgroundColor = Self.overlayBackgroundColor
    overlayView.translatesAutoresizingMaskIntoConstraints = false
    backdropView.addSubview(overlayView)
    NSLayoutConstraint.activate([
      overlayView.topAnchor.constraint(equalTo: backdropView.topAnchor),
      overlayView.leadingAnchor.constraint(equalTo: backdropView.leadingAnchor),
      overlayView.trailingAnchor.constraint(equalTo: backdropView.trailingAnchor),
      overlayView.bottomAnchor.constraint(equalTo: backdropView.bottomAnchor),
    ])

    // Floating card: margins on every side, every corner rounded — the AirPods
    // popup shape, unlike the edge-to-edge bottom sheet this replaces.
    cardView.layer.cornerRadius = Self.cardCornerRadius
    cardView.layer.cornerCurve = .continuous
    cardView.layer.maskedCorners = [
      .layerMinXMinYCorner, .layerMaxXMinYCorner,
      .layerMinXMaxYCorner, .layerMaxXMaxYCorner,
    ]
    cardView.clipsToBounds = true
    cardView.translatesAutoresizingMaskIntoConstraints = false
    view.addSubview(cardView)
    cardView.addGestureRecognizer(
      UIPanGestureRecognizer(target: self, action: #selector(handlePan))
    )

    // Real Liquid Glass material — `.regular` is the adaptive frosted-chrome
    // style. Not interactive: it's the card's background, not a control.
    let glassEffect = UIGlassEffect(style: .regular)
    glassEffect.isInteractive = false
    let glassView = UIVisualEffectView(effect: glassEffect)
    glassView.translatesAutoresizingMaskIntoConstraints = false
    cardView.addSubview(glassView)
    NSLayoutConstraint.activate([
      glassView.topAnchor.constraint(equalTo: cardView.topAnchor),
      glassView.leadingAnchor.constraint(equalTo: cardView.leadingAnchor),
      glassView.trailingAnchor.constraint(equalTo: cardView.trailingAnchor),
      glassView.bottomAnchor.constraint(equalTo: cardView.bottomAnchor),
    ])

    // Action bar above the picker, not below — easier one-handed reach.
    let actionBar = makeActionBar()
    actionBar.translatesAutoresizingMaskIntoConstraints = false
    cardView.addSubview(actionBar)

    // Clear, so the glass material behind it stays visible.
    let datePickerContainer = UIView()
    datePickerContainer.translatesAutoresizingMaskIntoConstraints = false
    datePickerContainer.backgroundColor = .clear
    datePickerContainer.addSubview(datePicker)
    cardView.addSubview(datePickerContainer)

    datePicker.preferredDatePickerStyle = mode.resolvedDatePickerStyle(iosDisplay: iosDisplay)
    datePicker.datePickerMode = mode.uiDatePickerMode
    datePicker.timeZone = timeZone
    datePicker.minimumDate = minimumDate
    datePicker.maximumDate = maximumDate
    if let defaultValue {
      datePicker.date = defaultValue
    }
    datePicker.translatesAutoresizingMaskIntoConstraints = false

    cardBottomConstraint = cardView.bottomAnchor.constraint(
      equalTo: view.safeAreaLayoutGuide.bottomAnchor, constant: -Self.cardBottomMargin
    )

    // Leading + width (not centerX): both recomputed every layout pass by
    // `updateHorizontalCardLayout()`, since the right-pane position is a raw
    // geometry query Auto Layout can't express as a fixed anchor.
    cardLeadingConstraint = cardView.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 0)
    cardWidthConstraint = cardView.widthAnchor.constraint(equalToConstant: 0)

    NSLayoutConstraint.activate([
      backdropView.topAnchor.constraint(equalTo: view.topAnchor),
      backdropView.leadingAnchor.constraint(equalTo: view.leadingAnchor),
      backdropView.trailingAnchor.constraint(equalTo: view.trailingAnchor),
      backdropView.bottomAnchor.constraint(equalTo: view.bottomAnchor),

      cardLeadingConstraint,
      cardWidthConstraint,
      cardBottomConstraint,

      actionBar.topAnchor.constraint(equalTo: cardView.topAnchor),
      actionBar.leadingAnchor.constraint(equalTo: cardView.leadingAnchor),
      actionBar.trailingAnchor.constraint(equalTo: cardView.trailingAnchor),
      actionBar.heightAnchor.constraint(equalToConstant: Self.actionBarHeight),

      datePickerContainer.topAnchor.constraint(equalTo: actionBar.bottomAnchor),
      datePickerContainer.leadingAnchor.constraint(equalTo: cardView.leadingAnchor),
      datePickerContainer.trailingAnchor.constraint(equalTo: cardView.trailingAnchor),
      datePickerContainer.bottomAnchor.constraint(equalTo: cardView.bottomAnchor),

      datePicker.topAnchor.constraint(equalTo: datePickerContainer.topAnchor),
      datePicker.leadingAnchor.constraint(equalTo: datePickerContainer.leadingAnchor),
      datePicker.trailingAnchor.constraint(equalTo: datePickerContainer.trailingAnchor),
      datePicker.bottomAnchor.constraint(equalTo: datePickerContainer.bottomAnchor),
    ])
  }

  override func viewDidLayoutSubviews() {
    super.viewDidLayoutSubviews()

    updateHorizontalCardLayout()

    // cardView reports a phantom 34pt bottom safe-area inset despite clearing
    // the home indicator with margin to spare (measured directly, not a
    // UIDatePicker quirk). Canceling it moves where safeAreaLayoutGuide
    // sits, so cardBottomConstraint is adjusted to compensate.
    if !hasCanceledPhantomSafeArea {
      let measuredBottomInset = view.safeAreaInsets.bottom
      if measuredBottomInset > 0 {
        hasCanceledPhantomSafeArea = true
        additionalSafeAreaInsets.bottom = -measuredBottomInset
        cardBottomConstraint.constant = -(Self.cardBottomMargin + measuredBottomInset)
        view.setNeedsLayout()
        view.layoutIfNeeded()
      }
    }

    guard !hasPresented else { return }
    // Start off-screen (below the bottom edge) before the first layout pass settles
    // the card's real (content-hugging) height, then animate it into place.
    cardView.transform = CGAffineTransform(translationX: 0, y: cardView.bounds.height + Self.cardBottomMargin)
  }

  override func viewDidAppear(_ animated: Bool) {
    super.viewDidAppear(animated)
    guard !hasPresented else { return }
    hasPresented = true
    UIView.animate(withDuration: Self.keyboardAnimationDuration, delay: 0, options: [Self.keyboardAnimationOptions]) {
      self.cardView.transform = .identity
    }
  }

  func dismissProgrammatically() {
    close { [weak self] in self?.onCancel() }
  }

  /// Centered and width-capped by default. On a foldable that's open/
  /// partially-open *and* landscape (unfolded flat, hinge vertical), the
  /// card instead sits in the right-hand pane only, clear of the hinge.
  /// Runs every layout pass, since hinge angle/orientation can change live.
  private func updateHorizontalCardLayout() {
    let screenWidth = view.bounds.width
    let screenHeight = view.bounds.height
    let safeLeft = view.safeAreaInsets.left
    let safeRight = view.safeAreaInsets.right
    let isLandscape = screenWidth > screenHeight

    var rightPaneMinX: CGFloat?
    if isLandscape, isHingeOpen, #available(iOS 27.1, *) {
      // The hinge crease is a "division" region. `includeInactive` because
      // the Duo simulator reports it with `isActive == false` even fully
      // open — `isHingeOpen` above is the real gate, so this is safe. Only
      // a region taller than wide is a left/right (vertical) crease.
      rightPaneMinX = view.reservedRegions(kind: .division, options: [.includeInactive])
        .filter { $0.frame.height > $0.frame.width }
        .map(\.frame)
        .max { $0.maxX < $1.maxX }?
        .maxX
    }

    let leading: CGFloat
    let width: CGFloat
    if let paneMinX = rightPaneMinX {
      // Right pane only; `paneMaxX` is the real screen edge.
      let paneMaxX = screenWidth - safeRight
      let available = paneMaxX - paneMinX - Self.cardSideMargin * 2
      width = min(max(available, 0), Self.cardMaxWidth)
      leading = paneMaxX - Self.cardSideMargin - width
    } else {
      let available = screenWidth - safeLeft - safeRight - Self.cardSideMargin * 2
      width = min(max(available, 0), Self.cardMaxWidth)
      leading = safeLeft + (screenWidth - safeLeft - safeRight - width) / 2
    }

    cardLeadingConstraint.constant = leading
    cardWidthConstraint.constant = width
  }

  /// Single prominent "Done" pill + a smaller, de-emphasized "Cancel" — both
  /// icon-only (checkmark/xmark), matching iOS 26's own Done/Cancel icon
  /// convention rather than text. Accessibility labels are still read off
  /// `UIBarButtonItem`'s system items rather than hardcoded, so VoiceOver
  /// stays localized to the device language without a hand-maintained
  /// translation table — same property ADR 0006 established for the old
  /// toolbar, carried forward even though the visible label is gone.
  private func makeActionBar() -> UIView {
    let container = UIView()
    container.backgroundColor = .clear

    let doneTitle = UIBarButtonItem(barButtonSystemItem: .done, target: nil, action: nil).title ?? "Done"
    let cancelTitle = UIBarButtonItem(barButtonSystemItem: .cancel, target: nil, action: nil).title ?? "Cancel"

    var doneConfig = UIButton.Configuration.filled()
    doneConfig.image = UIImage(systemName: "checkmark")
    doneConfig.cornerStyle = .capsule
    doneConfig.contentInsets = NSDirectionalEdgeInsets(top: 10, leading: 16, bottom: 10, trailing: 16)
    let doneButton = UIButton(configuration: doneConfig)
    doneButton.accessibilityLabel = doneTitle
    doneButton.addTarget(self, action: #selector(handleConfirmTapped), for: .touchUpInside)
    doneButton.translatesAutoresizingMaskIntoConstraints = false
    container.addSubview(doneButton)

    var cancelConfig = UIButton.Configuration.plain()
    cancelConfig.image = UIImage(systemName: "xmark")
    cancelConfig.baseForegroundColor = .secondaryLabel
    cancelConfig.contentInsets = NSDirectionalEdgeInsets(top: 10, leading: 10, bottom: 10, trailing: 10)
    let cancelButton = UIButton(configuration: cancelConfig)
    cancelButton.accessibilityLabel = cancelTitle
    cancelButton.addTarget(self, action: #selector(handleCancelTapped), for: .touchUpInside)
    cancelButton.translatesAutoresizingMaskIntoConstraints = false
    container.addSubview(cancelButton)

    NSLayoutConstraint.activate([
      cancelButton.leadingAnchor.constraint(equalTo: container.leadingAnchor, constant: Self.actionBarHorizontalInset),
      cancelButton.centerYAnchor.constraint(equalTo: container.centerYAnchor),

      doneButton.trailingAnchor.constraint(equalTo: container.trailingAnchor, constant: -Self.actionBarHorizontalInset),
      doneButton.centerYAnchor.constraint(equalTo: container.centerYAnchor),
    ])

    return container
  }

  private func close(completion: @escaping () -> Void) {
    guard !isClosing else { return }
    isClosing = true
    UIView.animate(
      withDuration: Self.keyboardAnimationDuration, delay: 0, options: [Self.keyboardAnimationOptions],
      animations: {
        self.cardView.transform = CGAffineTransform(translationX: 0, y: self.cardView.bounds.height + Self.cardBottomMargin)
      },
      completion: { _ in
        self.presentingViewController?.dismiss(animated: false, completion: completion)
      }
    )
  }

  @objc private func handleBackdropTap() {
    close { [weak self] in self?.onCancel() }
  }

  @objc private func handleCancelTapped() {
    close { [weak self] in self?.onCancel() }
  }

  @objc private func handleConfirmTapped() {
    let date = datePicker.date
    close { [weak self] in self?.onConfirm(date) }
  }

  @objc private func handlePan(_ gesture: UIPanGestureRecognizer) {
    let translation = gesture.translation(in: cardView)
    switch gesture.state {
    case .changed:
      if translation.y > 0 {
        cardView.transform = CGAffineTransform(translationX: 0, y: translation.y)
      }
    case .ended, .cancelled:
      let velocity = gesture.velocity(in: cardView).y
      if translation.y > 80 || velocity > 500 {
        close { [weak self] in self?.onCancel() }
      } else {
        UIView.animate(withDuration: Self.keyboardAnimationDuration, delay: 0, options: [Self.keyboardAnimationOptions]) {
          self.cardView.transform = .identity
        }
      }
    default:
      break
    }
  }
}

private extension NitroPickMode {
  var uiDatePickerMode: UIDatePicker.Mode {
    switch self {
    case .date: return .date
    case .time: return .time
    case .datetime: return .dateAndTime
    }
  }
}
