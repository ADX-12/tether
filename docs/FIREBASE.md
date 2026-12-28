# Set up the relay

Needed only to use Tether while the devices are on different networks. Console wording can change slightly over time.

1. Open [console.firebase.google.com](https://console.firebase.google.com) and create a project. The free Spark plan is enough; Analytics is not needed.
2. **Realtime Database** > Create Database. Pick a region near you and **locked mode**. Copy the database URL shown above the data.
3. **Authentication** > Get started > Sign-in method > enable **Email/Password**.
4. **Authentication** > Users > Add user. Use a new, long password that you use nowhere else.
5. **Authentication** > Settings > User actions: turn off sign-up, so nobody else can create accounts in your project.
6. **Project settings** > General: copy the **Web API key**. If none is shown, add a Web app first.
7. On the Mac: Tether > Settings > Relay for different networks > **Set Up Relay**. Enter the key, URL, email and password.
8. Copy the rules it shows, paste them in **Realtime Database > Rules**, and Publish. Then choose **Test and Turn On**.
9. Connect the phone once on the same Wi-Fi. It receives the setup by itself.
10. To use mobile data, turn off **Wi-Fi only** in the phone's Settings.

To check it, switch the phone to another network. Its Home screen should say "Connected through the relay".

## Usage

Files grow by a third in transit, and the free plan limits how much you can download each month. See Realtime Database > Usage in the
console for your limit and current use. On the free plan, going over pauses the relay rather than costing money.
