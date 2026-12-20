using System;
using System.Diagnostics;
using System.IO;
using System.Reflection;
using System.Windows.Forms;

internal static class Program
{
    [STAThread]
    private static int Main()
    {
        try
        {
            string directory = Path.Combine(
                Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
                "PictureCleanup");
            Directory.CreateDirectory(directory);
            string scriptPath = Path.Combine(directory, "PictureCleanup.ps1");

            using (Stream input = Assembly.GetExecutingAssembly().GetManifestResourceStream("PictureCleanup.ps1"))
            {
                if (input == null)
                {
                    throw new InvalidOperationException("Het ingebedde PowerShell-script ontbreekt.");
                }
                using (FileStream output = new FileStream(scriptPath, FileMode.Create, FileAccess.Write, FileShare.Read))
                {
                    input.CopyTo(output);
                }
            }

            ProcessStartInfo startInfo = new ProcessStartInfo();
            startInfo.FileName = Path.Combine(
                Environment.SystemDirectory,
                @"WindowsPowerShell\v1.0\powershell.exe");
            if (!File.Exists(startInfo.FileName))
            {
                throw new FileNotFoundException("Windows PowerShell 5.1 is niet gevonden.", startInfo.FileName);
            }

            startInfo.Arguments = "-STA -NoProfile -ExecutionPolicy RemoteSigned -WindowStyle Hidden -File \"" + scriptPath + "\"";
            startInfo.WorkingDirectory = directory;
            startInfo.UseShellExecute = false;
            startInfo.CreateNoWindow = true;
            startInfo.WindowStyle = ProcessWindowStyle.Hidden;

            using (Process process = Process.Start(startInfo))
            {
                if (process == null)
                {
                    throw new InvalidOperationException("PowerShell kon niet worden gestart.");
                }
                process.WaitForExit();
                return process.ExitCode;
            }
        }
        catch (Exception exception)
        {
            MessageBox.Show(
                exception.ToString(),
                "Picture Cleanup kon niet starten",
                MessageBoxButtons.OK,
                MessageBoxIcon.Error);
            return 1;
        }
    }
}
