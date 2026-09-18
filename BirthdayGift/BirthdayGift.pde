import processing.serial.*;
import java.util.ArrayDeque;

/*
  ==============================================================
                      HAPPY BIRTHDAY MOM
                     Interactive Tilt Gift
  ==============================================================

  Arduino -> Processing serial format (one line per sample):

      ax,ay,az,gx,gy,gz

  Example:
      120,-80,16320,15,-4,2

  Controls:
      R = Recalibrate
      P = Pause / Resume

  Calibration:
      Keep the gift still for about one second.

  Notes on the rewrite:
    * The serial thread now ONLY parses and queues samples.
      All maths and all drawing happen on the animation thread,
      so the gift box can no longer be moved half-way through a
      frame (that was the source of the box "jumping").
    * Smoothing is frame-rate independent, so the motion looks
      the same whether the sensor sends 50 or 200 samples/sec.
    * Every drawing state (rectMode, textAlign, fonts) is set
      explicitly, so nothing leaks between frames.
    * The gradient background and the wrapped card text are
      cached instead of being rebuilt 60 times a second.
    * Fonts are created once in setup(). Creating fonts inside
      draw() was causing periodic stutter.
  ==============================================================
*/


// =============================================================
// SERIAL
// =============================================================

Serial nano;

final String PREFERRED_PORT = "COM4";
final int    BAUD_RATE      = 115200;

boolean serialReady = false;      // a port was opened
boolean demoMode    = false;      // no sensor: follow the mouse

// Samples handed over from the serial thread to the draw thread.
final ArrayDeque<float[]> inbox = new ArrayDeque<float[]>();
final int MAX_INBOX = 120;        // ~1 s of data, then oldest is dropped

volatile int lastPacketMillis = 0;
final int SENSOR_STALE_MS = 1500;


// =============================================================
// SENSOR AXIS DIRECTIONS
// =============================================================

final float ROLL_SIGN  = 1;
final float PITCH_SIGN = 1;
final float YAW_SIGN   = 1;


// =============================================================
// ORIENTATION
// =============================================================

float roll, pitch, yaw;                 // filtered sensor orientation
float zeroRoll, zeroPitch, zeroYaw;     // resting orientation
float gyroBiasX, gyroBiasY, gyroBiasZ;  // gyro offsets at rest

float visualRoll, visualPitch, visualYaw;   // smoothed for display
float giftRoll, giftPitch, giftYaw;         // smoothed again for the box

// Complementary filter weights (must add up to 1).
final float GYRO_WEIGHT  = 0.98;
final float ACCEL_WEIGHT = 1 - GYRO_WEIGHT;

// Smoothing expressed as "fraction per 1/60 s", made frame-rate
// independent in smoothTowards().
final float VISUAL_SMOOTHING = 0.14;
final float GIFT_SMOOTHING   = 0.075;

final float GYRO_SCALE = 131.0;         // MPU-6050, +/-250 deg/s


// =============================================================
// CALIBRATION
// =============================================================

final int REQUIRED_CALIBRATION_SAMPLES = 100;
final int MIN_CALIBRATION_TIME = 700;
final int MAX_CALIBRATION_TIME = 1800;

int   calibrationSamples;
int   calibrationStartTime;
float calibrationGX, calibrationGY, calibrationGZ;
float calibrationAX, calibrationAY, calibrationAZ;

boolean calibrated = false;
boolean paused     = false;

int lastSensorMillis = 0;   // 0 = "no timing reference yet"
int lastFrameMillis  = 0;


// =============================================================
// TILT ZONES
// =============================================================

int zone = 0;           // zone the sensor is in
int displayZone = 0;    // zone currently printed on the card
int pendingZone = 0;    // zone that will be printed after the fade

// Hysteresis: harder to enter a zone than to leave it, so the
// message cannot flicker on the threshold.
final float ENTER_TILT = 27;
final float EXIT_TILT  = 15;

// A message also has to stay up for a moment before it can change.
final int ZONE_DWELL_MS = 450;
int lastZoneChangeTime = 0;


// =============================================================
// CARD ANIMATION
// =============================================================

float cardAlpha = 255;
float cardScale = 1;

boolean changingMessage = false;
int messageChangeTime = 0;

final int FADE_OUT_MS = 200;
final int FADE_IN_MS  = 240;


// =============================================================
// MESSAGES
// =============================================================

final String[] titles = {
  "Happy Birthday",
  "You are the best mother.",
  "You do lots of things for me.",
  "You care for me"
};

final String[] bodies = {
  "Tilt the gift to open another note.",
  "Every day I am lucky that you are my mom.",
  "Thank you for everything!",
  "You help me and have always supported me."
};


// =============================================================
// FONTS
// =============================================================

PFont titleFont, titleFontSmall, bodyFont, headerFont, panelFont;
PFont smallFont, tinyFont;


// =============================================================
// CACHES
// =============================================================

PGraphics backdrop;           // gradient + soft circles, drawn once

String cachedTitle = "";      // wrapped text for the current message
String cachedBody  = "";
int    cachedTextZone = -1;
float  cachedTextWidth = -1;

float cardW, cardH, cardX, cardY;   // card layout
float sceneScale = 1;               // overall scale for small screens


// =============================================================
// EFFECTS
// =============================================================

final ArrayList<Confetti> confetti = new ArrayList<Confetti>();
final ArrayList<Balloon>  balloons = new ArrayList<Balloon>();

final int MAX_CONFETTI = 80;
final int BURST_CONFETTI = 16;


// =============================================================
// SETUP
// =============================================================

void setup() {

  fullScreen(P3D);
  surface.setTitle("A Birthday Surprise For Mom");

  smooth(4);
  frameRate(60);

  buildFonts();
  buildLayout();
  buildBackdrop();

  for (int i = 0; i < 35; i++) confetti.add(new Confetti(true));
  for (int i = 0; i < 7;  i++) balloons.add(new Balloon());

  openSerial();

  lastFrameMillis = millis();
  startCalibration();
}


// -------------------------------------------------------------
// Fonts: created once, and only from families that exist on this
// machine, so the card never falls back to a mismatched face.
// -------------------------------------------------------------

void buildFonts() {

  String serif = pickFont(new String[] { "Georgia", "Times New Roman", "Serif" });
  String sans  = pickFont(new String[] { "Verdana", "Tahoma", "Arial", "SansSerif" });

  titleFont      = createFont(serif, 52, true);
  titleFontSmall = createFont(serif, 42, true);
  bodyFont       = createFont(serif, 24, true);
  headerFont     = createFont(serif, 25, true);
  panelFont      = createFont(serif, 27, true);
  smallFont      = createFont(sans, 13, true);
  tinyFont       = createFont(sans, 11, true);
}


String pickFont(String[] preferred) {

  String[] available = PFont.list();

  for (String want : preferred) {
    for (String have : available) {
      if (have.equalsIgnoreCase(want) || have.toLowerCase().startsWith(want.toLowerCase())) {
        return have;
      }
    }
  }

  return preferred[preferred.length - 1];
}


// -------------------------------------------------------------
// Layout: everything is derived from the window size once, so the
// card and the gift can never overlap on a small screen.
// -------------------------------------------------------------

void buildLayout() {

  sceneScale = constrain(min(width / 1600.0, height / 900.0), 0.6, 1.4);

  cardW = min(820, width * 0.53);
  cardH = min(400, height * 0.47);
  cardX = width * 0.64;
  cardY = height * 0.51;

  cachedTextZone = -1;   // force the wrapped text to be rebuilt
}


// -------------------------------------------------------------
// Backdrop: the gradient used to be redrawn row by row every
// frame. It is static, so it is rendered once into an image.
// -------------------------------------------------------------

void buildBackdrop() {

  backdrop = createGraphics(width, height);
  backdrop.beginDraw();
  backdrop.noStroke();

  color c1 = color(255, 235, 245);
  color c2 = color(255, 217, 195);
  color c3 = color(255, 200, 220);

  for (int y = 0; y < height; y++) {

    float t = y / (float) height;

    color mix = (t < 0.55)
      ? lerpColor(c1, c2, t / 0.55)
      : lerpColor(c2, c3, (t - 0.55) / 0.45);

    backdrop.stroke(mix);
    backdrop.line(0, y, width, y);
  }

  backdrop.noStroke();
  backdrop.fill(255, 255, 255, 30);
  backdrop.ellipse(width * 0.08, height * 0.25, 280, 280);
  backdrop.ellipse(width * 0.92, height * 0.72, 340, 340);

  backdrop.endDraw();
}


// -------------------------------------------------------------
// Serial: try the preferred port, then fall back to the first
// port that opens. If nothing opens, the gift follows the mouse
// instead of sitting frozen.
// -------------------------------------------------------------

void openSerial() {

  String[] ports = Serial.list();

  println();
  println("Available serial ports:");
  printArray(ports);

  if (tryPort(PREFERRED_PORT)) return;

  for (String p : ports) {
    if (!p.equals(PREFERRED_PORT) && tryPort(p)) return;
  }

  demoMode = true;

  println("No sensor found. Running in mouse demo mode.");
}


boolean tryPort(String name) {

  try {
    nano = new Serial(this, name, BAUD_RATE);
    nano.clear();
    nano.bufferUntil('\n');

    serialReady = true;

    println("Connected to " + name);
    return true;
  }
  catch (Exception e) {
    return false;
  }
}


// =============================================================
// MAIN DRAW
// =============================================================

void draw() {

  int now = millis();
  float frameDt = constrain((now - lastFrameMillis) / 1000.0, 0.001, 0.1);
  lastFrameMillis = now;

  consumeSensor();
  updateSmoothing(frameDt);
  updateZone();
  updateCardAnimation();
  updateBalloons();
  updateConfetti();

  // Clearing is what resets the depth buffer as well; without it
  // the 3D gift slowly fills up with stale depth information.
  background(255, 235, 245);

  // ---- layer 1: flat art behind the gift -------------------
  hint(DISABLE_DEPTH_TEST);
  imageMode(CORNER);
  image(backdrop, 0, 0);
  drawBalloons();
  drawConfetti();
  hint(ENABLE_DEPTH_TEST);

  // ---- layer 2: the gift -----------------------------------
  drawGiftScene();

  // ---- layer 3: interface ----------------------------------
  hint(DISABLE_DEPTH_TEST);
  drawCard();
  drawTiltIndicator();
  drawHeader();
  drawStatusBadge();
  drawCalibrationOverlay();
  hint(ENABLE_DEPTH_TEST);
}


// =============================================================
// SERIAL EVENT  (runs on the serial thread)
// =============================================================
//
// This only parses and queues. Touching the orientation here is
// what made the box glitch: draw() could read half-updated
// angles while this thread was writing them.

void serialEvent(Serial port) {

  String line = port.readStringUntil('\n');
  if (line == null) return;

  line = trim(line);
  if (line.length() == 0) return;

  String[] parts = split(line, ',');
  if (parts.length != 6) return;

  float[] sample = new float[6];

  for (int i = 0; i < 6; i++) {
    try {
      sample[i] = Float.parseFloat(trim(parts[i]));
    }
    catch (NumberFormatException e) {
      return;                       // malformed packet, ignore it
    }
  }

  synchronized (inbox) {
    while (inbox.size() >= MAX_INBOX) inbox.removeFirst();
    inbox.addLast(sample);
  }

  lastPacketMillis = millis();
}


// =============================================================
// SENSOR CONSUMPTION  (runs on the draw thread)
// =============================================================

void consumeSensor() {

  float[][] batch = null;

  synchronized (inbox) {
    if (!inbox.isEmpty()) {
      batch = inbox.toArray(new float[inbox.size()][]);
      inbox.clear();
    }
  }

  if (paused) {
    lastSensorMillis = 0;           // resume without a time jump
    return;
  }

  if (batch == null) {
    if (demoMode) demoSample();
    return;
  }

  int now = millis();

  if (lastSensorMillis == 0) lastSensorMillis = now;

  float elapsed = (now - lastSensorMillis) / 1000.0;
  lastSensorMillis = now;

  // Share the elapsed time over the packets that arrived, and
  // never trust a gap caused by a serial stall.
  float dt = constrain(elapsed / batch.length, 0.001, 0.05);

  for (float[] s : batch) integrate(s, dt);
}


// -------------------------------------------------------------
// One sample through calibration or the complementary filter.
// -------------------------------------------------------------

void integrate(float[] s, float dt) {

  float ax = s[0], ay = s[1], az = s[2];
  float gx = s[3], gy = s[4], gz = s[5];

  if (!calibrated) {
    collectCalibration(ax, ay, az, gx, gy, gz);
    return;
  }

  float rollRate  = (gx - gyroBiasX) / GYRO_SCALE;
  float pitchRate = (gy - gyroBiasY) / GYRO_SCALE;
  float yawRate   = (gz - gyroBiasZ) / GYRO_SCALE;

  // The accelerometer is useless as an angle reference while the
  // gift is being shaken, so it is only trusted near 1 g.
  float magnitude = sqrt(ax * ax + ay * ay + az * az);
  boolean accelUsable = magnitude > 12000 && magnitude < 21000;

  roll  += rollRate  * dt;
  pitch += pitchRate * dt;
  yaw   += yawRate   * dt;

  if (accelUsable) {

    float accelRoll  = degrees(atan2(ay, az));
    float accelPitch = degrees(atan2(-ax, sqrt(ay * ay + az * az)));

    roll  = GYRO_WEIGHT * roll  + ACCEL_WEIGHT * accelRoll;
    pitch = GYRO_WEIGHT * pitch + ACCEL_WEIGHT * accelPitch;
  }
}


// -------------------------------------------------------------
// Mouse fallback so the gift still works with no sensor.
// -------------------------------------------------------------

void demoSample() {

  if (!calibrated) {
    for (int i = 0; i < 4; i++) collectCalibration(0, 0, 16384, 0, 0, 0);
    return;
  }

  roll  = map(mouseX, 0, width,  -40, 40);
  pitch = map(mouseY, height, 0, -40, 40);
  yaw   = roll * 0.4;
}


// =============================================================
// CALIBRATION
// =============================================================

void startCalibration() {

  calibrated = false;
  calibrationSamples = 0;
  calibrationStartTime = millis();

  calibrationGX = calibrationGY = calibrationGZ = 0;
  calibrationAX = calibrationAY = calibrationAZ = 0;

  lastSensorMillis = 0;

  synchronized (inbox) { inbox.clear(); }

  roll = pitch = yaw = 0;
  visualRoll = visualPitch = visualYaw = 0;
  giftRoll = giftPitch = giftYaw = 0;

  zone = displayZone = pendingZone = 0;
  lastZoneChangeTime = millis();
  cachedTextZone = -1;

  changingMessage = false;
  cardAlpha = 255;
  cardScale = 1;

  println("Calibration started.");
}


void collectCalibration(float ax, float ay, float az,
                        float gx, float gy, float gz) {

  calibrationGX += gx;
  calibrationGY += gy;
  calibrationGZ += gz;

  calibrationAX += ax;
  calibrationAY += ay;
  calibrationAZ += az;

  calibrationSamples++;

  int elapsed = millis() - calibrationStartTime;

  boolean enough = calibrationSamples >= REQUIRED_CALIBRATION_SAMPLES
                && elapsed >= MIN_CALIBRATION_TIME;

  // The time-out only applies once data is actually arriving,
  // otherwise an unplugged sensor would "finish" with no samples.
  boolean timedOut = elapsed >= MAX_CALIBRATION_TIME
                  && calibrationSamples > 0;

  if (enough || timedOut) finishCalibration();
}


void finishCalibration() {

  if (calibrationSamples <= 0) return;

  float n = calibrationSamples;

  gyroBiasX = calibrationGX / n;
  gyroBiasY = calibrationGY / n;
  gyroBiasZ = calibrationGZ / n;

  float avgAX = calibrationAX / n;
  float avgAY = calibrationAY / n;
  float avgAZ = calibrationAZ / n;

  zeroRoll  = degrees(atan2(avgAY, avgAZ));
  zeroPitch = degrees(atan2(-avgAX, sqrt(avgAY * avgAY + avgAZ * avgAZ)));
  zeroYaw   = 0;

  roll  = visualRoll  = zeroRoll;
  pitch = visualPitch = zeroPitch;
  yaw   = visualYaw   = 0;

  giftRoll = giftPitch = giftYaw = 0;

  zone = displayZone = pendingZone = 0;
  lastZoneChangeTime = millis();
  calibrated = true;

  println();
  println("==============================");
  println("CALIBRATION COMPLETE");
  println("Samples:    " + calibrationSamples);
  println("Gyro bias:  " + nf(gyroBiasX, 1, 2) + ", "
                         + nf(gyroBiasY, 1, 2) + ", "
                         + nf(gyroBiasZ, 1, 2));
  println("Zero roll:  " + nf(zeroRoll, 1, 2));
  println("Zero pitch: " + nf(zeroPitch, 1, 2));
  println("==============================");
}


// =============================================================
// SMOOTHING
// =============================================================
//
// lerp() with a fixed factor moves faster when the frame rate is
// higher. This converts "fraction per 60th of a second" into the
// correct amount for the frame that was actually rendered, so the
// gift glides identically on any machine.

float smoothTowards(float current, float target, float amount, float dt) {

  float k = 1 - pow(1 - amount, dt * 60.0);

  return current + (target - current) * k;
}


void updateSmoothing(float dt) {

  visualRoll  = smoothTowards(visualRoll,  roll,  VISUAL_SMOOTHING, dt);
  visualPitch = smoothTowards(visualPitch, pitch, VISUAL_SMOOTHING, dt);
  visualYaw   = smoothTowards(visualYaw,   yaw,   VISUAL_SMOOTHING, dt);

  if (!calibrated) return;

  float targetRoll  = applyDeadZone(ROLL_SIGN  * (visualRoll  - zeroRoll),  1.2);
  float targetPitch = applyDeadZone(PITCH_SIGN * (visualPitch - zeroPitch), 1.2);
  float targetYaw   = applyDeadZone(YAW_SIGN   * (visualYaw   - zeroYaw),   1.5);

  targetRoll  = constrain(targetRoll,  -35, 35);
  targetPitch = constrain(targetPitch, -35, 35);
  targetYaw   = constrain(targetYaw,   -45, 45);

  giftRoll  = smoothTowards(giftRoll,  targetRoll,  GIFT_SMOOTHING, dt);
  giftPitch = smoothTowards(giftPitch, targetPitch, GIFT_SMOOTHING, dt);
  giftYaw   = smoothTowards(giftYaw,   targetYaw,   GIFT_SMOOTHING, dt);
}


float applyDeadZone(float value, float deadZone) {

  if (abs(value) < deadZone) return 0;

  return (value > 0) ? value - deadZone : value + deadZone;
}


// =============================================================
// TILT ZONE DETECTION
// =============================================================

void updateZone() {

  if (!calibrated) return;

  float p = PITCH_SIGN * (visualPitch - zeroPitch);
  float r = ROLL_SIGN  * (visualRoll  - zeroRoll);

  int next = zone;

  if (zone == 0) {

    if      (p >  ENTER_TILT && abs(p) >= abs(r)) next = 1;
    else if (p < -ENTER_TILT && abs(p) >= abs(r)) next = 2;
    else if (abs(r) > ENTER_TILT && abs(r) > abs(p)) next = 3;
  }
  else {

    if      (p >  EXIT_TILT && abs(p) >= abs(r) * 0.65) next = 1;
    else if (p < -EXIT_TILT && abs(p) >= abs(r) * 0.65) next = 2;
    else if (abs(r) > EXIT_TILT && abs(r) >= abs(p) * 0.65) next = 3;
    else if (abs(p) < EXIT_TILT && abs(r) < EXIT_TILT) next = 0;
  }

  if (next == zone) return;

  // A message has to stay readable for a moment, and a new fade
  // never interrupts one that is still running.
  if (changingMessage) return;
  if (millis() - lastZoneChangeTime < ZONE_DWELL_MS) return;

  zone = next;
  pendingZone = next;

  changingMessage = true;
  messageChangeTime = millis();
  lastZoneChangeTime = messageChangeTime;

  burstConfetti();
}


// =============================================================
// CARD ANIMATION
// =============================================================

void updateCardAnimation() {

  if (!changingMessage) return;

  int elapsed = millis() - messageChangeTime;

  if (elapsed < FADE_OUT_MS) {

    float t = elapsed / (float) FADE_OUT_MS;

    cardAlpha = lerp(255, 0, t);
    cardScale = lerp(1, 0.97, t);
  }
  else if (elapsed < FADE_OUT_MS + FADE_IN_MS) {

    // The text is swapped while the card is invisible, so the old
    // message is never seen fading out with the new words on it.
    displayZone = pendingZone;

    float t = (elapsed - FADE_OUT_MS) / (float) FADE_IN_MS;

    cardAlpha = lerp(0, 255, t);
    cardScale = lerp(0.97, 1, t);
  }
  else {

    displayZone = pendingZone;

    cardAlpha = 255;
    cardScale = 1;

    changingMessage = false;
  }
}


// =============================================================
// CONFETTI
// =============================================================

void burstConfetti() {

  int room = MAX_CONFETTI - confetti.size();
  int count = min(BURST_CONFETTI, room);

  for (int i = 0; i < count; i++) confetti.add(new Confetti(false));
}


void updateConfetti() {

  for (int i = confetti.size() - 1; i >= 0; i--) {

    Confetti c = confetti.get(i);
    c.update();

    if (c.dead()) confetti.remove(i);
  }
}


void drawConfetti() {

  rectMode(CENTER);
  noStroke();

  for (Confetti c : confetti) c.draw();
}


// =============================================================
// BALLOONS
// =============================================================

void updateBalloons() {

  for (Balloon b : balloons) b.update();
}


void drawBalloons() {

  for (Balloon b : balloons) b.draw();
}


// =============================================================
// GIFT SCENE
// =============================================================

void drawGiftScene() {

  ambientLight(70, 65, 75);
  directionalLight(255, 255, 255, -0.5, 0.6, -1);
  directionalLight(255, 170, 160, 0.7, -0.3, -0.4);

  pushMatrix();

  translate(width * 0.22, height * 0.53, 0);

  rotateY(radians(giftYaw));
  rotateX(radians(giftPitch));
  rotateZ(radians(giftRoll));

  scale(1.22 * sceneScale);

  drawGift();

  popMatrix();

  noLights();
}


void drawGift() {

  noStroke();

  // Box
  fill(236, 78, 118);
  specular(255, 190, 205);
  shininess(40);
  box(150, 108, 150);

  // Ribbon around the box
  fill(255, 206, 64);
  specular(255, 230, 140);
  shininess(70);
  box(20, 110, 152);
  box(152, 110, 20);

  // Lid
  pushMatrix();
  translate(0, -62, 0);

  fill(255, 118, 152);
  specular(255, 210, 220);
  shininess(45);
  box(168, 24, 168);

  // Ribbon across the lid
  fill(255, 206, 64);
  specular(255, 230, 140);
  shininess(70);
  box(170, 10, 20);
  box(20, 10, 170);

  popMatrix();

  // Bow
  pushMatrix();
  translate(0, -82, 0);

  fill(255, 196, 48);
  sphereDetail(16);
  sphere(16);

  pushMatrix();
  translate(-26, -2, 0);
  rotateZ(radians(-18));
  box(40, 16, 20);
  popMatrix();

  pushMatrix();
  translate(26, -2, 0);
  rotateZ(radians(18));
  box(40, 16, 20);
  popMatrix();

  popMatrix();
}


// =============================================================
// CARD
// =============================================================

void drawCard() {

  refreshCardText();

  float fade = cardAlpha / 255.0;

  pushMatrix();
  translate(cardX, cardY);
  scale(cardScale);

  rectMode(CENTER);

  // Shadow (fades with the card, so it cannot be left hanging
  // in the air during a message change).
  noStroke();
  fill(100, 45, 65, 45 * fade);
  rect(14, 18, cardW, cardH, 34);

  // Paper
  fill(255, 252, 249, cardAlpha);
  stroke(220, 150, 110, cardAlpha);
  strokeWeight(3);
  rect(0, 0, cardW, cardH, 34);

  // Inner border
  noFill();
  stroke(211, 159, 72, 160 * fade);
  strokeWeight(2);
  rect(0, 0, cardW - 30, cardH - 30, 25);

  // Corner dots
  noStroke();
  fill(229, 89, 124, cardAlpha);
  ellipse(-cardW * 0.39, -cardH * 0.37, 8, 8);
  ellipse( cardW * 0.39, -cardH * 0.37, 8, 8);

  fill(245, 186, 60, cardAlpha);
  ellipse(-cardW * 0.39, cardH * 0.37, 7, 7);
  ellipse( cardW * 0.39, cardH * 0.37, 7, 7);

  // Header
  textAlign(CENTER, CENTER);
  textFont(smallFont);
  fill(194, 70, 108, cardAlpha);
  text("A MESSAGE FOR MOM", 0, -cardH * 0.36);

  // Title
  textFont(titles[displayZone].length() > 24 ? titleFontSmall : titleFont);
  textLeading(50);
  fill(82, 32, 55, cardAlpha);
  text(cachedTitle, 0, -5);

  // Body
  textFont(bodyFont);
  textLeading(32);
  fill(125, 73, 91, cardAlpha);
  text(cachedBody, 0, cardH * 0.25);

  popMatrix();
}


// -------------------------------------------------------------
// Word wrapping is only redone when the message changes, not on
// every frame.
// -------------------------------------------------------------

void refreshCardText() {

  if (displayZone == cachedTextZone && cardW == cachedTextWidth) return;

  textFont(titles[displayZone].length() > 24 ? titleFontSmall : titleFont);
  cachedTitle = wrapText(titles[displayZone], cardW - 70);

  textFont(bodyFont);
  cachedBody = wrapText(bodies[displayZone], cardW - 100);

  cachedTextZone = displayZone;
  cachedTextWidth = cardW;
}


String wrapText(String value, float maxWidth) {

  String[] words = split(value, ' ');

  StringBuilder result = new StringBuilder();
  String line = "";

  for (String word : words) {

    String test = (line.length() == 0) ? word : line + " " + word;

    if (line.length() > 0 && textWidth(test) > maxWidth) {
      result.append(line).append('\n');
      line = word;
    }
    else {
      line = test;
    }
  }

  return result.append(line).toString();
}


// =============================================================
// HEADER
// =============================================================

void drawHeader() {

  textFont(headerFont);
  textAlign(LEFT, CENTER);
  fill(88, 38, 61, 225);
  text("A Little Birthday Surprise", 35, 35);

  textFont(tinyFont);
  textAlign(RIGHT, CENTER);
  fill(90, 40, 62, 175);
  text("R  Recalibrate     P  Pause", width - 35, 35);
}


// =============================================================
// TILT INDICATOR
// =============================================================

void drawTiltIndicator() {

  if (!calibrated) return;

  float x = width * 0.22;
  float y = height * 0.79;

  float p = constrain(visualPitch - zeroPitch, -90, 90);
  float r = constrain(visualRoll  - zeroRoll,  -90, 90);

  rectMode(CENTER);
  noStroke();
  fill(255, 250, 248, 185);
  rect(x, y, 190, 120, 20);

  noFill();
  stroke(100, 60, 75, 80);
  strokeWeight(2);
  ellipse(x, y - 7, 70, 70);
  line(x - 32, y - 7, x + 32, y - 7);
  line(x, y - 39, x, y + 25);

  // The dot is clamped to the circle rather than to a square, so
  // it can never sit outside the dial on a strong diagonal tilt.
  float dx = constrain(r, -30, 30);
  float dy = -constrain(p, -30, 30);
  float len = sqrt(dx * dx + dy * dy);

  if (len > 30) {
    dx = dx / len * 30;
    dy = dy / len * 30;
  }

  noStroke();
  fill(225, 85, 125, 235);
  ellipse(x + dx, y - 7 + dy, 13, 13);

  textFont(tinyFont);
  textAlign(CENTER, CENTER);
  fill(90, 45, 65, 175);
  text("PITCH " + nf(p, 1, 1) + "°    ROLL " + nf(r, 1, 1) + "°", x, y + 44);
}


// =============================================================
// CALIBRATION OVERLAY
// =============================================================

void drawCalibrationOverlay() {

  if (calibrated) return;

  boolean waiting = calibrationSamples == 0;

  rectMode(CORNER);
  noStroke();
  fill(80, 35, 55, 45);
  rect(0, 0, width, height);

  float x = width / 2.0;
  float y = height / 2.0;

  rectMode(CENTER);
  fill(255, 251, 248, 245);
  rect(x, y, 400, 185, 28);

  textAlign(CENTER, CENTER);

  textFont(panelFont);
  fill(90, 35, 58);
  text(waiting ? "Waiting for the gift..." : "Getting everything ready...", x, y - 55);

  textFont(smallFont);
  fill(130, 75, 92);
  text(waiting ? "Checking the connection" : "Keep the gift still", x, y - 20);

  float progress = constrain(calibrationSamples / (float) REQUIRED_CALIBRATION_SAMPLES, 0, 1);

  float barW = 290;
  float barH = 12;

  noStroke();
  fill(235, 215, 218);
  rect(x, y + 18, barW, barH, barH / 2);

  if (progress > 0.001) {

    float fillW = barW * progress;

    fill(225, 91, 128);
    rect(x - barW / 2 + fillW / 2, y + 18, fillW, barH, min(barH / 2, fillW / 2));
  }

  textFont(tinyFont);
  fill(120, 65, 85);
  text(int(progress * 100) + "%", x, y + 48);
}


// =============================================================
// STATUS BADGE
// =============================================================

void drawStatusBadge() {

  String label = null;

  if (paused) {
    label = "●  SENSOR PAUSED";
  }
  else if (demoMode) {
    label = "●  MOUSE DEMO MODE";
  }
  else if (serialReady && millis() - lastPacketMillis > SENSOR_STALE_MS) {
    label = "●  WAITING FOR SENSOR";
  }

  if (label == null) return;

  rectMode(CENTER);
  noStroke();
  fill(255, 250, 248, 235);
  rect(width - 115, 75, 175, 36, 18);

  textFont(tinyFont);
  textAlign(CENTER, CENTER);
  fill(100, 45, 65);
  text(label, width - 115, 75);
}


// =============================================================
// CONFETTI CLASS
// =============================================================

class Confetti {

  float x, y;
  float w, h;
  float rotation, rotationSpeed;
  float vx, vy;
  float life, maxLife;
  color col;

  Confetti(boolean background) {

    if (background) {
      x = random(width);
      y = random(-20, height);
      maxLife = random(500, 1000);
      life = random(0, maxLife);
    }
    else {
      x = random(width * 0.08, width * 0.92);
      y = random(-60, -10);
      maxLife = random(180, 300);
      life = maxLife;
    }

    w = random(5, 10);
    h = random(7, 14);

    rotation = random(TWO_PI);
    rotationSpeed = random(-0.07, 0.07);

    vx = random(-0.45, 0.45);
    vy = random(1.1, 2.7);

    col = CONFETTI_COLORS[int(random(CONFETTI_COLORS.length))];
  }

  void update() {

    x += vx;
    y += vy;

    rotation += rotationSpeed;

    vx *= 0.999;    // air resistance
    vy += 0.008;    // gravity

    life--;
  }

  boolean dead() {

    return life <= 0 || y > height + 40;
  }

  void draw() {

    // Fades in near the top of its life as well as out at the end,
    // so a fresh piece never pops into view at full opacity.
    float alpha = constrain(life / 35.0, 0, 1)
                * constrain((maxLife - life) / 8.0, 0, 1);

    pushMatrix();
    translate(x, y);
    rotate(rotation);

    fill(col, 210 * alpha);
    rect(0, 0, w, h, 2);

    popMatrix();
  }
}


// Built once instead of per particle.
final color[] CONFETTI_COLORS = {
  color(255, 92, 132),
  color(255, 201, 54),
  color(255, 160, 180),
  color(130, 200, 170),
  color(170, 150, 220)
};


// =============================================================
// BALLOON CLASS
// =============================================================

class Balloon {

  float x, baseY, y;
  float r;
  float speed, phase;
  color col;

  Balloon() {

    x = random(40, max(41, width - 40));
    baseY = random(70, 180);
    y = baseY;

    r = random(20, 32);
    speed = random(0.4, 0.8);
    phase = random(TWO_PI);

    col = BALLOON_COLORS[int(random(BALLOON_COLORS.length))];
  }

  void update() {

    phase += 0.012 * speed;
    y = baseY + sin(phase) * 8;
  }

  void draw() {

    stroke(90, 40, 60, 80);
    strokeWeight(1);
    line(x, y + r * 0.9, x, y + r * 2.8);

    noStroke();
    fill(col);
    ellipse(x, y, r * 1.15, r * 1.35);

    fill(255, 90);
    ellipse(x - r * 0.2, y - r * 0.22, r * 0.26, r * 0.36);
  }
}


final color[] BALLOON_COLORS = {
  color(255, 92, 132, 210),
  color(255, 170, 80, 210),
  color(255, 120, 160, 210),
  color(120, 190, 220, 200)
};


// =============================================================
// KEYBOARD
// =============================================================

void keyPressed() {

  if (key == 'r' || key == 'R') {
    startCalibration();
    return;
  }

  if (key == 'p' || key == 'P') {

    paused = !paused;

    if (!paused) {
      // Throw away whatever piled up while paused, otherwise the
      // gift would snap through a second of stored motion.
      synchronized (inbox) { inbox.clear(); }
      lastSensorMillis = 0;
    }

    println(paused ? "Sensor paused." : "Sensor resumed.");
  }
}
